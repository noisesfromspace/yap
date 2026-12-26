local M = {}

local state = require("harness.state")
local util = require("harness.util")
local picker = require("harness.ui.picker")
local session = require("harness.session")
local frontmatter = require("harness.model.frontmatter")
local paths = require("harness.path")
local remembered = {}
local discovered = {}

local function loaded(buf)
  return type(buf) == "number" and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].yap
end

--- Retain a child's identity and outcome, never its conversation or tool history.
function M.remember(child, parent)
  local path = session.display_path(child)
  local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(child, 0, 200, false)) or {}
  remembered[child] = {
    parent = parent,
    created_at = fm.created_at,
    label = vim.b[child].yap_agent or session.live_label(child, parent),
    path = path,
    project = vim.b[child].yap_project_cwd,
    status = picker.state(child),
    activity_time = path and session.activity_time(fm, path),
  }
end

--- Discover saved descendants once per opened parent, without adopting them.
function M.discover(buf)
  if discovered[buf] then
    return
  end
  local path = session.display_path(buf)
  if not path or path == "" then
    return
  end
  local scope = paths.session_dir(vim.b[buf].yap_project_cwd or vim.fn.getcwd())
  if paths.under_sessions_root(path) then
    scope = vim.fn.fnamemodify(path, ":h")
    while scope ~= paths.sessions_root() and vim.fn.fnamemodify(scope, ":h") ~= paths.sessions_root() do
      scope = vim.fn.fnamemodify(scope, ":h")
    end
  end
  local candidates, children = {}, {}
  discovered[buf] = children
  for _, dir in ipairs(paths.session_dirs(scope)) do
    local transcript = paths.transcript_in(dir)
    local ok, lines = pcall(vim.fn.readfile, transcript, "", 200)
    local fm = ok and frontmatter.parse(lines)
    if fm and fm.kind ~= "eval" and fm.subagent_parent and fm.subagent_parent ~= "" then
      candidates[vim.fs.normalize(transcript)] = {
        parent_dir = paths.expand_home(fm.subagent_parent),
        label = fm.agent or session.label(transcript, fm.description),
        path = vim.fs.normalize(transcript),
        project = vim.b[buf].yap_project_cwd,
        status = "done",
        created_at = fm.created_at,
        activity_time = session.activity_time(fm, transcript),
      }
    end
  end
  local dirs = { [vim.fs.normalize(vim.fn.fnamemodify(path, ":h"))] = true }
  local added = true
  while added do
    added = false
    for child, meta in pairs(candidates) do
      local dir = vim.fs.normalize(vim.fn.fnamemodify(child, ":h"))
      if dirs[meta.parent_dir] and not dirs[dir] then
        children[child], dirs[dir], added = meta, true, true
        candidates[child] = nil
      end
    end
  end
end

--- Release retained children when their parent closes (also safe for a child).
function M.forget(buf)
  discovered[buf] = nil
  local meta = remembered[buf]
  if not meta or not loaded(meta.parent) then
    remembered[buf] = nil
  end
  for child, meta in pairs(remembered) do
    if meta.parent == buf then
      remembered[child] = nil
    end
  end
end

local function plain(text)
  return tostring(text):gsub("%s+", " ")
end

local function activity(node, name, text, hl)
  node.children[#node.children + 1] = {
    key = node.key .. ":" .. name,
    kind = "activity",
    buf = node.buf,
    owner = node.owner,
    depth = node.depth + 1,
    text = plain(text),
    hl = hl,
    children = {},
  }
end

local function details(node, parent)
  local buf = node.buf
  local live = not state.pending_approvals[buf] and state.running[buf] and state.live[buf]
  if live then
    local ms = live.since and math.max(0, os.time() - live.since) * 1000 or live.ms or 0
    local name = live.name or "tool"
    if name:match("^subagent ·") then
      name = "Waiting for subagent"
    end
    activity(node, "tool", name .. string.format(" · %.0fs", ms / 1000))
  end
  local id = vim.b[buf].yap_subagent_id
  local phase = parent and state.subagent_phase[parent]
  if state.running[buf] and not state.pending_approvals[buf] and not live and phase and phase[id] then
    local status, detail = phase[id]:match("^([^|]+)|?(.*)$")
    activity(node, "phase", status == "text" and "Writing response" or detail ~= "" and detail or status)
  end
  local retry = state.retrying[buf]
  if retry then
    activity(node, "retry", string.format("retry %s/%s", retry.attempt, retry.of), "YapNeeds")
  end
  if state.errors[buf] then
    activity(node, "error", state.errors[buf], "YapError")
  end
  local scratch = vim.b[buf].yap_scratch
  local queued = scratch and vim.api.nvim_buf_is_valid(scratch) and vim.b[scratch].yap_queue_armed
  for _, marker in ipairs({
    { "steer", state.steer[buf] },
    { "queue", queued },
    { "clear", state.clear_queued[buf] },
    { "compact", state.compact_queued[buf] },
    { "model switch", state.model_switch[buf] },
  }) do
    if marker[2] ~= nil and marker[2] ~= false then
      activity(node, marker[1], marker[1] .. " pending", "YapNeeds")
    end
  end
end

--- Ordered nested nodes: {key, kind, buf?, depth, text, hl?, children}.
--- Session nodes also expose status, earlier (closed settled children without
--- attention-needed descendants), and (roots only) auto_accept.
--- Roots retain buffer order; siblings sort newest-created first, then path.
--- No windows, filesystem reads, timers, or finished tool history.
function M.rows()
  local open, by_dir, parents, nodes, saved, by_path = {}, {}, {}, {}, {}, {}
  for buf in pairs(state.sessions) do
    if loaded(buf) then
      local e = frontmatter.end_line(buf)
      local fm = e and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false)) or {}
      fm = fm or {}
      if vim.b[buf].yap_kind ~= "eval" and fm.kind ~= "eval" then
        open[buf] = fm
        local path = vim.b[buf].yap_path or session.display_path(buf)
        by_dir[vim.fs.normalize(vim.fn.fnamemodify(path, ":h"))] = buf
        by_path[vim.fs.normalize(path)] = buf
      end
    end
  end
  for child, meta in pairs(remembered) do
    if open[meta.parent] and meta.path and not by_path[vim.fs.normalize(meta.path)] then
      by_path[vim.fs.normalize(meta.path)] = child
      by_dir[vim.fs.normalize(vim.fn.fnamemodify(meta.path, ":h"))] = child
    end
  end
  for owner, children in pairs(discovered) do
    if open[owner] then
      for path, meta in pairs(children) do
        if not by_path[path] then
          saved[path], nodes[path] = meta, true
          by_dir[vim.fs.normalize(vim.fn.fnamemodify(path, ":h"))] = path
        end
      end
    end
  end
  for path, meta in pairs(saved) do
    parents[path] = by_dir[meta.parent_dir]
  end
  for buf, fm in pairs(open) do
    local parent = vim.b[buf].yap_subagent_parent
    if not open[parent] then
      parent = fm.subagent_parent and by_dir[vim.fs.normalize(fm.subagent_parent)]
    end
    if parent and parent ~= buf then
      M.remember(buf, parent)
      parents[buf] = parent
    end
    nodes[buf] = true
  end
  for child, meta in pairs(remembered) do
    if not nodes[child] and open[meta.parent] and by_path[vim.fs.normalize(meta.path)] == child then
      nodes[child], parents[child] = true, meta.parent
    end
  end
  -- Malformed parent links must not hide sessions or recurse forever.
  for buf in pairs(parents) do
    local seen, p = { [buf] = true }, parents[buf]
    while p do
      if seen[p] then
        parents[buf] = nil
        break
      end
      seen[p], p = true, parents[p]
    end
  end
  local ids = vim.tbl_keys(nodes)
  local function identity(id)
    local meta = saved[id] or remembered[id] or {}
    return (open[id] or meta).created_at or "", meta.path or (open[id] and session.display_path(id)) or tostring(id)
  end
  table.sort(ids, function(a, b)
    if type(a) ~= type(b) then
      return type(a) == "number"
    end
    return a < b
  end)
  local roots = {}
  local function build(buf, depth, owner)
    owner = owner or buf
    local parent = parents[buf]
    local meta = saved[buf] or remembered[buf]
    local status = open[buf] and picker.state(buf) or meta.status
    if state.pending_approvals[buf] then
      status = "approval"
    end
    local label = open[buf] and (vim.b[buf].yap_agent or session.live_label(buf, parent)) or meta.label
    local node = {
      key = "session:" .. buf,
      kind = "session",
      buf = type(buf) == "number" and buf or nil,
      owner = owner,
      depth = depth,
      path = open[buf] and session.display_path(buf) or meta.path,
      status = status,
      activity_time = meta and meta.activity_time,
      project = open[buf] and vim.b[buf].yap_project_cwd or (meta and meta.project),
      children = {},
    }
    if not parent then
      node.auto_accept = state.auto_accept[buf] == true
    end
    local needs_attention = status == "running" or status == "approval" or status == "error"
    if open[buf] then
      details(node, parent)
    end
    local child_ids = {}
    for _, child in ipairs(ids) do
      if parents[child] == buf then
        child_ids[#child_ids + 1] = child
      end
    end
    table.sort(child_ids, function(a, b)
      local created_a, path_a = identity(a)
      local created_b, path_b = identity(b)
      if created_a ~= created_b then
        return created_a > created_b
      end
      return path_a < path_b
    end)
    for _, child in ipairs(child_ids) do
      local child_node, child_attention = build(child, depth + 1, owner)
      needs_attention = needs_attention or child_attention
      node.children[#node.children + 1] = child_node
      if child_node.status == "approval" then
        node.status = "approval"
      end
    end
    node.text = plain(label)
    local turn = state.running[buf]
    node.elapsed = turn and turn.started_at and util.since(math.max(0, (vim.uv.now() - turn.started_at) / 1000)) or ""
    local activity_text = {}
    for _, child in ipairs(node.children) do
      if child.kind == "activity" then
        local text = child.text:gsub(" · %d+s$", "")
        if text ~= "" then
          activity_text[#activity_text + 1] = text
        end
      end
    end
    node.activity = table.concat(activity_text, "; ")
    if node.activity == "" and turn and not state.pending_approvals[buf] then
      node.activity = "Working"
    end
    local approval = state.pending_approvals[buf]
    if approval then
      node.activity = (approval.tool or "tool") .. " approval" .. (node.activity ~= "" and "; " .. node.activity or "")
    end
    local settled = status == "done" or status == "stopped" or status == "waiting" or status == "idle"
    node.earlier = parent ~= nil and settled and not needs_attention and not open[buf]
    return node, needs_attention
  end
  for _, buf in ipairs(ids) do
    if not parents[buf] then
      roots[#roots + 1] = build(buf, 0)
    end
  end
  return roots
end

function M.refresh_needed()
  for buf in pairs(state.sessions) do
    if loaded(buf) and state.running[buf] then
      return true
    end
  end
  return false
end

return M
