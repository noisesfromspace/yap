local M = {}

local state = require("harness.state")
local paths = require("harness.path")
local util = require("harness.util")
local view = require("harness.ui.view")
local drawer = require("harness.ui.drawer")
local bar = require("harness.ui.bar")
local work = require("harness.ui.work")

local function harness()
  return require("harness")
end

local BOARD_NAME = "Yap Board"
local MAX_HISTORY_ROWS = 30 -- cap the settled-history list

-- Highlight groups: structure is colored, content stays default. Linked
-- (not fixed colors) so every colorscheme renders them.
local HL = {
  approval = "YapGuardApproval",
  granted = "YapGuardGranted",
  denied = "YapGuardDenied",
  meta = "YapGuardMeta",
  history = "YapGuardHistory",
  hint = "YapGuardHint",
  key = "YapGuardKey",
  command = "YapGuardCommand",
  prompt = "YapGuardPrompt",
  section = "YapGuardSection",
  visible = "YapGuardVisible",
}
view.link(HL.approval, "DiagnosticWarn")
view.link(HL.granted, "DiagnosticOk")
view.link(HL.denied, "DiagnosticError")
view.link(HL.meta, "Comment")
local function history_highlight()
  vim.api.nvim_set_hl(0, HL.history, {
    fg = vim.api.nvim_get_hl(0, { name = "Comment", link = false }).fg,
    italic = false,
    bold = false,
  })
end
history_highlight()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapGuardHistoryHighlight", { clear = true }),
  callback = history_highlight,
})
-- Keep buffer hints on Normal and statusline hints on their own surface.
-- Only replace our defaults on a theme change; explicit user overrides survive.
local hint_defaults = {}
local function hint_highlights()
  for _, surface in ipairs({
    { "", "Normal" },
    { "Status", "StatusLine" },
    { "StatusNC", "StatusLineNC" },
  }) do
    local suffix, base = unpack(surface)
    for _, kind in ipairs({ "Hint", "Key" }) do
      local name = "YapGuard" .. kind .. suffix
      local current = vim.api.nvim_get_hl(0, { name = name })
      current.default = nil
      local owned = hint_defaults[name] and vim.deep_equal(current, hint_defaults[name])
      local hl = { link = base, default = not owned }
      if kind == "Key" then
        hl = vim.api.nvim_get_hl(0, { name = base, link = false })
        hl.bold, hl.italic, hl.default = true, false, not owned
      end
      vim.api.nvim_set_hl(0, name, hl)
      -- Store only defaults we installed, not pre-existing overrides.
      if not next(current) or vim.deep_equal(current, hint_defaults[name]) then
        hint_defaults[name] = vim.api.nvim_get_hl(0, { name = name })
        hint_defaults[name].default = nil
      end
    end
  end
end
hint_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapGuardHintHighlights", { clear = true }),
  callback = hint_highlights,
})
view.link(HL.command, "Title")
view.link(HL.prompt, "Comment")
view.link(HL.section, "Title")
local function visibility_highlight()
  vim.api.nvim_set_hl(0, HL.visible, { underline = true, default = true })
end
visibility_highlight()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapGuardVisibilityHighlight", { clear = true }),
  callback = visibility_highlight,
})

-- The shortcut line uses bold keys and theme-native labels. It lives in the window's statusline so
-- it cannot scroll out of view; when the window-local statusline is not drawn
-- (see render) it falls back to the last buffer line.
local function hint_key(s)
  return { text = s, hl = HL.key }
end
local function hint_rest(s)
  return { text = s, hl = HL.hint }
end

-- Highlight groups for the session ID and live counts above the rows.
local BAR = {
  title = "YapGuardBarTitle",
  sep = "YapGuardBarSep",
  description = "YapGuardBarDescription",
  parked = "YapGuardBarParked",
  meta = "YapGuardBarMeta",
}
view.link(BAR.title, "Title")
view.link(BAR.sep, "Comment")
view.link(BAR.description, "Directory")
view.link(BAR.parked, "DiagnosticWarn")
view.link(BAR.meta, "Comment")

local ns = vim.api.nvim_create_namespace("yap.guard.hl")

local boards = {} -- owner -> board projection
local next_result = 0

local function output_session(row)
  if not row or row.kind == "approval" then
    return nil
  end
  local buf = row.buf
  if buf and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].yap then
    return buf
  end
end

local function actionable(row)
  return row and (row.approval or row)
end

local function hint_segments(row, status)
  row = actionable(row)
  local segments = {}
  local function action(key, label)
    if status and key == "?" then
      segments[#segments + 1] = { text = "%=" }
    elseif #segments > 0 then
      segments[#segments + 1] = hint_rest(" · ")
    end
    segments[#segments + 1] = hint_key(key)
    segments[#segments + 1] = hint_rest(" " .. label)
  end
  if row and row.kind == "approval" then
    action("r", "approve")
    action("d", "deny")
  end
  if row and row.path then
    action("Enter", "open")
  end
  if output_session(row) then
    action("t", "output")
  end
  action("?", "help")
  return segments
end

function M.statusline()
  local win, buf = bar.target(vim.api.nvim_get_current_buf())
  win = win or vim.api.nvim_get_current_win()
  local board = boards[vim.b[buf].yap_owner]
  local row = board and board.rows and board.rows[vim.api.nvim_win_get_cursor(win)[1]]
  local parts = {}
  local suffix = win == vim.api.nvim_get_current_win() and "Status" or "StatusNC"
  for _, seg in ipairs(hint_segments(row, true)) do
    parts[#parts + 1] = seg.hl and bar.segment(seg.text, seg.hl .. suffix) or seg.text
  end
  return " " .. table.concat(parts) .. " "
end

--- The session whose board shows `buf`'s guard state. A subagent has no board
--- of its own: it shares its parent's, so every child event re-renders the
--- parent's board and the parent's auto-accept covers it.
local function board_owner(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return buf
  end
  local parent = vim.b[buf].yap_subagent_parent
  if parent and vim.api.nvim_buf_is_valid(parent) and vim.b[parent].yap then
    return parent
  end
  return buf
end

function M.cycle_session(backwards)
  local current = vim.api.nvim_get_current_buf()
  local source = current
  local targets, board, board_win = {}, nil, nil
  for _, candidate in pairs(boards) do
    local win = drawer.win_in_tab(candidate.buf)
    if win then
      board, board_win = candidate, win
      break
    end
  end
  if board then
    M.touch()
    for _, line in ipairs(board.session_lines) do
      targets[#targets + 1] = { buf = board.rows[line].buf, line = line }
    end
  else
    local function collect(nodes)
      for _, node in ipairs(nodes) do
        if node.kind == "session" then
          if node.buf and vim.api.nvim_buf_is_loaded(node.buf) then
            targets[#targets + 1] = { buf = node.buf }
          end
          collect(node.children)
        end
      end
    end
    collect(work.rows())
  end
  if #targets == 0 then
    return
  end
  local from_board = board and source == board.buf
  local cursor_line = from_board and vim.api.nvim_win_get_cursor(board_win)[1]
  local index
  if from_board then
    local row = board.rows[cursor_line]
    current = row and row.kind == "session" and row.buf
  end
  for i, target in ipairs(targets) do
    if target.buf == current then
      index = i
      break
    end
  end
  if from_board and not index then
    for i, target in ipairs(targets) do
      if target.line <= cursor_line then
        index = i
      end
    end
  end
  local next_index = index and ((index - 1 + (backwards and -1 or 1)) % #targets + 1) or (backwards and #targets or 1)
  local target = targets[next_index]
  if from_board then
    harness().reveal_call(paths.session_path(target.buf))
  else
    require("harness.session.buffers").switch_buf(target.buf)
    require("harness.ui.winbar").apply(vim.api.nvim_get_current_win())
  end
  if board_win then
    vim.api.nvim_win_set_cursor(board_win, { target.line, 0 })
  end
end

function M.is_visible(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  for _, board in pairs(boards) do
    for _, win in ipairs(vim.fn.win_findbuf(board.buf)) do
      if vim.api.nvim_win_get_tabpage(win) == tab then
        return true
      end
    end
  end
  return false
end

--- The session's guard buffer, without creating it. A subagent resolves to its
--- parent's board.
function M.buf(owner)
  owner = board_owner(owner)
  local board = boards[owner]
  return board and vim.api.nvim_buf_is_valid(board.buf) and board.buf or nil
end

local function ensure_board(owner)
  owner = board_owner(owner)
  if M.buf(owner) then
    return boards[owner]
  end
  local buf = util.find_or_create_buffer(BOARD_NAME .. " #" .. owner, false, true)
  local board = { buf = buf, collapsed = {}, approval_open = {}, earlier_open = {}, recent_open = {} }
  boards[owner] = board
  vim.b[buf].yap_owner = owner
  vim.bo[buf].buflisted = false
  vim.api.nvim_create_autocmd("BufAdd", {
    buffer = buf,
    callback = function()
      vim.bo[buf].buflisted = false
    end,
  })
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "" -- plain text; rows carry their own highlights
  vim.api.nvim_create_autocmd("CursorMoved", {
    buf = buf,
    callback = function()
      M.request_refresh()
    end,
  })
  return board
end

function M.forget(owner)
  local board = boards[owner]
  local buf = board and vim.api.nvim_buf_is_valid(board.buf) and board.buf or nil
  boards[owner] = nil
  state.auto_accept[owner] = nil
  if buf then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

--- Decode a tool-call argument JSON into the primary target, raw (newlines
--- and heredocs preserved) so the detail can break it at operators.
local function decode_raw(args)
  if not args or args == "" then
    return ""
  end
  local ok, a = pcall(vim.json.decode, args)
  if ok and type(a) == "table" then
    return a.command or a.path or a.url or a.file or vim.inspect(a)
  end
  return tostring(args)
end

-- ─── Rows ──────────────────────────────────────────────────────────────────

local function session_path(buf)
  return vim.fs.normalize(paths.session_path(buf) or vim.api.nvim_buf_get_name(buf))
end

local function approval_row(buf, ev)
  return {
    kind = "approval",
    key = "approval:" .. buf .. ":" .. (ev.id or ""),
    buf = buf,
    path = session_path(buf),
    ev = ev,
    call = state.last_tool_call[buf], -- the gated tool call, for Inspect
    tool = ev.tool or "tool",
    raw_command = decode_raw(ev.command),
    reason = ev.reason or "",
    ts = ev.ts or "",
  }
end

--- Record a resolved approval in this Neovim process's board history. The
--- board never reads the audit log back: it accumulates granted/denied/
--- timed-out decisions from the moment Neovim starts, so it is empty on
--- startup and reflects only what happened while this Neovim was open. `req`
--- is the matching approval_request (its tool/command/reason explain what was
--- gated); it may be nil for a timeout with no parked request, so fields fall
--- back. `approved` is true/false, or nil for a timeout. `auto` marks an
--- approval the frontend granted without the human answering (auto-accept),
--- which the summary labels "Auto-allowed" instead of "Allowed".
function M.record_result(buf, req, approved, auto)
  req = req or {}
  local kind = approved == nil and "timeout" or (approved and "granted" or "denied")
  local ts = os.date("%Y-%m-%dT%H:%M:%S")
  -- A subagent's decision lands on the parent's board: key the history by the
  -- board's session path, but keep the row's own `path` (and tool call) on
  -- the buffer the call actually ran in, so Inspect opens the right session.
  local history_path = session_path(board_owner(buf))
  local history = state.settled_approvals[history_path] or {}
  state.settled_approvals[history_path] = history
  next_result = next_result + 1
  table.insert(history, 1, {
    kind = kind,
    key = "resolved:" .. next_result,
    path = session_path(buf),
    buf = buf,
    call = state.last_tool_call[buf], -- { id, occurrence } of the gated tool call (or nil)
    tool = req.tool or "tool",
    raw_command = decode_raw(req.command),
    reason = req.reason or "",
    auto = auto == true,
    ts = ts,
  })
  if #history > MAX_HISTORY_ROWS then
    history[#history] = nil
  end
end

-- ─── Rendering ─────────────────────────────────────────────────────────────

local function pending_lines(row, expanded)
  local prompt = row.tool == "bash" and "$ " or ((row.tool or "tool") .. " ")
  local summary = {
    { text = prompt, hl = HL.prompt },
    { text = view.collapse(row.raw_command), hl = HL.command },
  }
  local reason = view.collapse(row.reason)
  if reason ~= "" then
    local compact = reason:gsub(" target outside allowed write paths %(pre%-run%)$", " outside allowed paths")
    if row.tool and compact:sub(1, #row.tool + 1) == row.tool .. " " then
      compact = compact:sub(#row.tool + 2)
    end
    summary[#summary + 1] = { text = " · " .. compact, hl = HL.approval }
  end
  local detail = {}
  if expanded then
    local raw_lines = vim.split(row.raw_command, "\n", { plain = true })
    for i, line in ipairs(raw_lines) do
      detail[#detail + 1] = {
        { text = "  " .. (i == 1 and prompt or string.rep(" ", #prompt)), hl = HL.prompt },
        { text = line, hl = HL.command },
      }
    end
    for _, line in ipairs(vim.split(row.reason, "\n", { plain = true })) do
      if line ~= "" then
        detail[#detail + 1] = { { text = "  " .. line, hl = HL.meta } }
      end
    end
  end
  return summary, detail
end

local OUTCOME = { granted = "Allowed", denied = "Denied", timeout = "Timed out" }

local function history_summary(row)
  local outcome = row.auto and row.kind == "granted" and "Auto-allowed" or OUTCOME[row.kind]
  return {
    { text = "    " .. outcome .. "  ", hl = HL.history },
    { text = (row.tool or "tool") .. " " .. view.collapse(row.raw_command or ""), hl = HL.history },
  }
end

local function render(board)
  local buf = board.buf
  local lines, highlights, row_map, key_lines = {}, {}, {}, {}

  local function emit_segments(segs)
    local line = #lines -- 0-based index of the line about to be appended
    local text = {}
    local col = 0
    for _, seg in ipairs(segs) do
      text[#text + 1] = seg.text
      if seg.hl then
        highlights[#highlights + 1] = { line, seg.hl, col, col + #seg.text }
      end
      col = col + #seg.text
    end
    lines[#lines + 1] = table.concat(text)
  end

  -- Emit a summary line plus its detail lines; every line maps back to `row`
  -- so row actions work on the detail lines too. Returns the 1-based summary
  -- line.
  local function emit_row(row, summary, detail)
    local start = #lines + 1
    emit_segments(summary)
    row_map[start] = row
    key_lines[row.key] = start
    for _, segs in ipairs(detail) do
      emit_segments(segs)
      row_map[#lines] = row
    end
    return start
  end

  local roots = work.rows()
  local selected_keys = {}
  for _, window in ipairs(vim.fn.win_findbuf(buf)) do
    local row = board.rows and board.rows[vim.api.nvim_win_get_cursor(window)[1]]
    if row then
      local ancestry, key, grouped = {}, row.key, false
      while key do
        ancestry[#ancestry + 1] = key
        grouped = grouped or key:sub(-8) == ":earlier"
        key = board.parents and board.parents[key]
      end
      if not grouped then
        for _, ancestor in ipairs(ancestry) do
          selected_keys[ancestor] = true
        end
      end
    end
  end
  local function group_children(node)
    local current, earlier = {}, {}
    for _, child in ipairs(node.children) do
      if child.kind == "session" or child.kind == "earlier" then
        group_children(child)
      end
      local target = child.earlier and not selected_keys[child.key] and earlier or current
      target[#target + 1] = child
    end
    if #earlier > 0 then
      local key = node.key .. ":earlier"
      current[#current + 1] = {
        key = key,
        kind = "earlier",
        owner = node.owner,
        depth = node.depth + 1,
        text = "Earlier subagents · " .. #earlier,
        children = earlier,
      }
    end
    node.children = current
  end
  for _, root in ipairs(roots) do
    group_children(root)
  end
  local win = vim.fn.win_findbuf(buf)[1]
  local width = (win and vim.api.nvim_win_get_width(win) or vim.o.columns)
  local glyphs = require("harness.ui.picker").glyphs()
  local name_width, status_width, activity_width, time_width = 0, 0, 0, 0
  local visible = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative == "" then
      visible[vim.api.nvim_win_get_buf(win)] = true
    end
  end
  local function measure(node, group_depth)
    group_depth = group_depth or 0
    if node.kind == "earlier" then
      if board.earlier_open[node.key] then
        for _, child in ipairs(node.children) do
          measure(child, group_depth + 1)
        end
      end
      return
    end
    node.state_text = glyphs[node.status] or ""
    node.display_title = node.text
    if node.depth == 0 then
      local path = node.path or (node.buf and session_path(node.buf))
      local id = path and paths.session_name(path)
      if id then
        node.display_title = "[" .. id .. "] " .. node.text
      end
    end
    local ev = node.kind == "session" and state.pending_approvals[node.buf]
    if ev then
      node.approval = approval_row(node.buf, ev)
      node.approval.owner = node.owner
      local summary = pending_lines(node.approval, false)
      local text = {}
      for _, seg in ipairs(summary) do
        text[#text + 1] = seg.text
      end
      node.activity_text = table.concat(text)
    else
      node.activity_text = node.activity or ""
    end
    if node.auto_accept then
      node.activity_text = harness().config.icons.auto_accept
        .. (node.activity_text ~= "" and " " .. node.activity_text or "")
    end
    name_width = math.max(
      name_width,
      vim.fn.strdisplaywidth(node.display_title)
        + (node.depth + group_depth) * 3
        + 2
        + (node.depth > 0 and vim.fn.strdisplaywidth(node.state_text) or 0)
    )
    status_width = math.max(status_width, vim.fn.strdisplaywidth(node.state_text))
    activity_width = math.max(activity_width, vim.fn.strdisplaywidth(node.activity_text))
    time_width = math.max(time_width, vim.fn.strdisplaywidth(node.elapsed or ""))
    if not board.collapsed[node.key] then
      for _, child in ipairs(node.children) do
        if child.kind == "session" or child.kind == "earlier" then
          measure(child, group_depth)
        end
      end
    end
  end
  for _, root in ipairs(roots) do
    measure(root)
  end
  name_width = math.min(45, name_width)
  if width < 85 then
    time_width = 0
  end
  local function extra(size)
    return size > 0 and size + 2 or 0
  end
  local available = width - status_width - 2 - extra(time_width)
  local title_budget = activity_width > 0 and math.floor(available * 0.6) or available
  name_width = math.min(name_width, math.max(8, title_budget))
  activity_width = math.min(activity_width, math.max(0, available - name_width - 2))
  local function cell(text, size)
    text = view.truncate_display(text, size)
    return text .. string.rep(" ", math.max(0, size - vim.fn.strdisplaywidth(text)))
  end
  board.approval_line = nil
  board.approval_lines, board.root_lines, board.session_lines, board.parents = {}, {}, {}, {}
  local function emit_node(node, parent_key, rail, last, archived)
    rail = rail or ""
    if node.kind == "earlier" then
      local expanded = board.earlier_open[node.key]
      emit_row(node, {
        {
          text = rail .. (last and "└─ " or "├─ ") .. node.text,
          hl = HL.history,
        },
      }, {})
      board.parents[node.key] = parent_key
      if expanded then
        local next_rail = rail .. (last and "   " or "│  ")
        for i, child in ipairs(node.children) do
          emit_node(child, node.key, next_rail, i == #node.children, true)
        end
      end
      return
    end
    node.path = node.path or (node.buf and vim.api.nvim_buf_is_valid(node.buf) and session_path(node.buf))
    node.call = node.kind == "activity" and state.last_tool_call[node.buf] or nil
    local collapsed = board.collapsed[node.key]
    local settled = node.depth == 0 and node.path and state.settled_approvals[node.path] or {}
    local expandable = state.pending_approvals[node.buf] ~= nil or #settled > 0
    for _, child in ipairs(node.children) do
      expandable = expandable or (child.kind == "session" or child.kind == "earlier")
    end
    local branch = parent_key and (rail .. (archived and "  " or last and "└─" or "├─")) or ""
    node.expandable = expandable
    local status_hl = archived and HL.history
      or node.status == "approval" and HL.approval
      or node.status == "error" and HL.denied
      or node.status == "running" and "DiagnosticInfo"
      or (node.status == "done" or node.status == "waiting") and HL.granted
      or HL.meta
    local summary
    if parent_key then
      local prefix = branch .. " "
      local title = node.text
      local used = vim.fn.strdisplaywidth(branch .. " " .. node.state_text .. " " .. title)
      summary = {
        { text = prefix, hl = archived and HL.history or HL.meta },
        { text = node.state_text .. " ", hl = status_hl },
        {
          text = cell(title, math.max(3, status_width + 2 + name_width - used + vim.fn.strdisplaywidth(title))),
          hl = archived and HL.history or HL.section,
        },
      }
    else
      summary = {
        { text = node.state_text .. " ", hl = status_hl },
        {
          text = cell(node.display_title, name_width + status_width + 1 - vim.fn.strdisplaywidth(node.state_text)),
          hl = archived and HL.history or HL.section,
        },
      }
    end
    if visible[node.buf] then
      local title = summary[#summary]
      local prefix = not parent_key and title.text:match("^%b[]%s+") or ""
      local description = title.text:sub(#prefix + 1):match("^(.-)%s*$")
      summary[#summary] = { text = prefix, hl = title.hl }
      summary[#summary + 1] = { text = description, hl = { title.hl, HL.visible } }
      summary[#summary + 1] = { text = title.text:sub(#prefix + #description + 1), hl = title.hl }
    end
    local function column(text, size)
      if size > 0 then
        summary[#summary + 1] = { text = "  " .. cell(text, size), hl = HL.meta }
      end
    end
    if node.approval and activity_width > 0 then
      summary[#summary + 1] = { text = "  " .. cell(node.activity_text, activity_width), hl = HL.approval }
    else
      column(node.activity_text, activity_width)
    end
    if archived then
      local age = require("harness.session").relative_age(node.activity_time)
      if age ~= "" then
        summary[#summary + 1] = { text = "  " .. age, hl = HL.history }
      end
    else
      column(node.elapsed or "", time_width)
    end
    -- Keep alignment between populated columns, never pad the end of a row.
    while #summary > 0 do
      local last = summary[#summary]
      last.text = last.text:gsub("%s+$", "")
      if last.text ~= "" then
        break
      end
      table.remove(summary)
    end
    local line = emit_row(node, summary, {})
    if node.buf and vim.api.nvim_buf_is_valid(node.buf) and vim.api.nvim_buf_is_loaded(node.buf) then
      board.session_lines[#board.session_lines + 1] = line
    end
    board.parents[node.key] = parent_key
    if node.depth == 0 then
      board.root_lines[#board.root_lines + 1] = line
    end
    if node.approval then
      board.approval_line = board.approval_line or line
      board.approval_lines[#board.approval_lines + 1] = line
    end
    local child_rail = rail .. (parent_key and (last and "   " or "│  ") or "")
    local detail_indent = child_rail
    if node.approval and board.approval_open[node.approval.key] then
      local _, detail = pending_lines(node.approval, true)
      for _, segments in ipairs(detail) do
        table.insert(segments, 1, { text = detail_indent .. "  ", hl = HL.meta })
        emit_segments(segments)
        row_map[#lines] = node
      end
    end
    if collapsed then
      return
    end
    local children = {}
    for _, child in ipairs(node.children) do
      if child.kind == "session" or child.kind == "earlier" then
        children[#children + 1] = child
      end
    end
    for i, child in ipairs(children) do
      emit_node(child, node.key, child_rail, i == #children and #settled == 0, archived)
    end
    if node.kind == "session" and node.depth == 0 and node.path then
      if #settled > 0 then
        local group = {
          key = node.key .. ":recent",
          kind = "recent",
          owner = node.owner,
        }
        emit_row(group, { { text = detail_indent .. "└─ Recent approvals · " .. #settled, hl = HL.history } }, {})
        board.parents[group.key] = node.key
        if board.recent_open[group.key] then
          for _, row in ipairs(settled) do
            row.owner = node.owner
            local summary = history_summary(row)
            summary[1].text = detail_indent .. "     " .. summary[1].text:gsub("^%s+", "")
            emit_row(row, summary, {})
            board.parents[row.key] = group.key
          end
        end
      end
    end
  end
  for _, node in ipairs(roots) do
    emit_node(node)
  end

  if #lines == 0 then
    emit_segments({ { text = "No open sessions.", hl = HL.meta } })
  end

  -- 'laststatus' 0 draws no statusline and 3 draws one for the whole editor,
  -- so a window-local one is not shown: keep the shortcuts in the buffer then
  -- rather than losing them.
  if vim.o.laststatus == 0 or vim.o.laststatus == 3 then
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    local win = vim.fn.win_findbuf(buf)[1]
    local row = win and row_map[vim.api.nvim_win_get_cursor(win)[1]]
    emit_segments(hint_segments(row))
  end

  local previous = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local changed = not vim.deep_equal(previous, lines)
  vim.bo[buf].modifiable = true
  if changed then
    local first, old_last, new_last = 1, #previous, #lines
    while first <= old_last and first <= new_last and previous[first] == lines[first] do
      first = first + 1
    end
    while old_last >= first and new_last >= first and previous[old_last] == lines[new_last] do
      old_last, new_last = old_last - 1, new_last - 1
    end
    vim.api.nvim_buf_set_lines(buf, first - 1, old_last, false, vim.list_slice(lines, first, new_last))
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(highlights) do
    vim.hl.range(buf, ns, h[2], { h[1], h[3] }, { h[1], h[4] })
  end
  vim.bo[buf].modifiable = false

  board.rows, board.key_lines = row_map, key_lines

  return key_lines, changed
end

--- Show the selected session owner's short ID and counts. A reused drawer window
--- showing ordinary content must not wear the guard bar.
function M.winbar()
  local win, buf = bar.target(vim.api.nvim_get_current_buf())
  local owner = vim.b[buf].yap_owner
  if not owner or M.buf(owner) ~= buf or not vim.api.nvim_buf_is_valid(owner) then
    return ""
  end

  local board = boards[owner]
  local row = board and board.rows and win and board.rows[vim.api.nvim_win_get_cursor(win)[1]]
  owner = row and row.owner or owner
  if not vim.api.nvim_buf_is_valid(owner) then
    return bar.segment("Yap Board", BAR.title)
  end
  local left_text = "Yap Board"
  local left = bar.segment("Yap Board ", BAR.title)
  local parked_count = vim.tbl_count(state.pending_approvals)
  local right, right_text = {}, {}
  if parked_count > 0 then
    local parked_label = ("Parked %d"):format(parked_count)
    right[#right + 1] = bar.segment(parked_label, BAR.parked)
    right_text[#right_text + 1] = parked_label
  end
  if state.auto_accept[owner] then
    local auto_text = harness().config.icons.auto_accept .. " auto"
    right[#right + 1] = bar.segment(auto_text, BAR.parked)
    right_text[#right_text + 1] = auto_text
  end

  -- Keep the panel title when the counts would not fit.
  local width = (win and vim.api.nvim_win_get_width(win) or vim.o.columns)
  local sep = bar.segment(" · ", BAR.sep)
  local right_w = #right_text > 0 and vim.fn.strdisplaywidth(table.concat(right_text, " · ")) + #right_text - 1 or 0
  if right_w == 0 or vim.fn.strdisplaywidth(left_text) + right_w + 2 > width then
    return left
  end
  return left .. "%=" .. table.concat(right, sep) .. " "
end

-- ─── Row actions ───────────────────────────────────────────────────────────

local function approve_row(row)
  if row.kind == "approval" then
    harness().answer_approval(row.buf, true)
  end
end

local function deny_row(row)
  if row.kind == "approval" then
    harness().answer_approval(row.buf, false)
  end
end

local function inspect_row(row)
  if row.path then
    harness().reveal_call(row.path, row.call)
  end
end

local function copy_bash_command(row)
  if row.tool ~= "bash" or row.raw_command == "" then
    return
  end
  -- Avoid clipboard=unnamedplus aliasing the unnamed write over the + register.
  local clipboard = vim.opt.clipboard:get()
  vim.opt.clipboard:remove("unnamedplus")
  vim.fn.setreg('"', row.raw_command)
  vim.opt.clipboard = clipboard
  vim.fn.setreg("+", row.raw_command)
end

-- ─── Board lifecycle ───────────────────────────────────────────────────────

local function install_keymaps(owner, board)
  if board.keys_installed then
    return
  end
  board.keys_installed = true
  local buf = board.buf
  local cfg = harness().config
  vim.keymap.set("n", "q", function()
    M.toggle()
  end, { buf = buf, silent = true, desc = "yap: close board" })
  if cfg.keymaps.live ~= "" then
    vim.keymap.set("n", cfg.keymaps.live, function()
      harness().live()
    end, { buf = buf, silent = true, desc = "yap: toggle live tool output" })
  end
  if cfg.keymaps.guard ~= "" then
    vim.keymap.set("n", cfg.keymaps.guard, function()
      M.toggle()
    end, { buf = buf, silent = true, desc = "yap: board" })
  end

  if cfg.keymaps.help ~= "" then
    vim.keymap.set("n", cfg.keymaps.help, function()
      vim.cmd.help("yap-board-shortcuts")
    end, { buf = buf, silent = true, desc = "yap: help" })
  end
  vim.keymap.set("n", "?", function()
    vim.cmd.help("yap-board-shortcuts")
  end, { buf = buf, silent = true, desc = "yap: board documentation" })

  local function toggle_fold()
    local row = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
    if
      row
      and row.kind ~= "earlier"
      and row.kind ~= "recent"
      and not row.approval
      and row.kind ~= "approval"
      and not (row.kind == "session" and row.expandable)
    then
      repeat
        local parent = board.parents[row.key]
        row = parent and board.rows[board.key_lines[parent]]
      until not row or row.kind == "earlier" or row.kind == "recent"
    end
    if not row then
      return
    end
    if row.kind == "earlier" then
      board.earlier_open[row.key] = not board.earlier_open[row.key]
    elseif row.kind == "recent" then
      board.recent_open[row.key] = not board.recent_open[row.key] or nil
    elseif row.approval or row.kind == "approval" then
      local approval = actionable(row)
      board.approval_open[approval.key] = not board.approval_open[approval.key]
    else
      board.collapsed[row.key] = not board.collapsed[row.key] or nil
    end
    M.touch(owner)
  end
  for _, key in ipairs({ "za", "<Tab>" }) do
    vim.keymap.set("n", key, toggle_fold, { buf = buf, silent = true, desc = "yap: toggle board entry" })
  end
  local function jump(lines, backwards)
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    local target = backwards and lines[#lines] or lines[1]
    for _, line in ipairs(lines) do
      if backwards and line < cur then
        target = line
      elseif not backwards and line > cur then
        target = line
        break
      end
    end
    if target then
      vim.api.nvim_win_set_cursor(0, { target, 0 })
    end
  end
  for key, backwards in pairs({
    ["]a"] = false,
    ["[a"] = true,
    ["]r"] = false,
    ["[r"] = true,
    ["]y"] = false,
    ["[y"] = true,
  }) do
    vim.keymap.set("n", key, function()
      if key:sub(2) == "y" then
        M.cycle_session(backwards)
        return
      end
      local targets = { a = board.approval_lines, r = board.root_lines }
      jump(targets[key:sub(2)], backwards)
    end, { buf = buf, silent = true, desc = "yap: next board entry" })
  end

  local function act(action, session)
    return function()
      local row = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
      if row then
        action(session and row or actionable(row))
      end
    end
  end
  local scratch = act(function(row)
    local target = row.buf
    if not target or not vim.api.nvim_buf_is_valid(target) or not vim.api.nvim_buf_is_loaded(target) then
      if not row.path then
        return
      end
      target = vim.fn.bufadd(row.path)
      vim.fn.bufload(target)
      require("harness.session.buffers").adopt(target, row.path)
    end
    harness().scratch_toggle(target, vim.api.nvim_get_current_win())
  end, true)
  vim.keymap.set("n", "s", scratch, { buf = buf, silent = true, desc = "yap: selected session scratch" })
  if cfg.keymaps.scratch ~= "" then
    vim.keymap.set(
      "n",
      cfg.keymaps.scratch,
      scratch,
      { buf = buf, silent = true, desc = "yap: selected session scratch" }
    )
  end
  vim.keymap.set(
    "n",
    "t",
    act(function(row)
      local target = output_session(row)
      if target then
        harness().live(target, vim.api.nvim_get_current_win())
      elseif row.kind == "approval" then
        vim.notify("This call is waiting for approval and has not run yet", vim.log.levels.INFO)
      else
        vim.notify("Live output is unavailable: the session is no longer loaded", vim.log.levels.INFO)
      end
    end),
    { buf = buf, silent = true, desc = "yap: selected session output" }
  )
  vim.keymap.set("n", "r", act(approve_row), { buf = buf, silent = true, desc = "yap: approve board row" })
  vim.keymap.set("n", "d", act(deny_row), { buf = buf, silent = true, desc = "yap: deny board row" })
  vim.keymap.set(
    "n",
    "i",
    act(function(row)
      if row.path then
        board.saved_view = vim.fn.winsaveview()
        harness().reveal_call(row.path, row.call, "current")
      end
    end),
    { buf = buf, silent = true, desc = "yap: replace board with transcript" }
  )
  vim.keymap.set(
    "n",
    "<CR>",
    act(function(row)
      if row.kind == "earlier" or row.kind == "recent" then
        toggle_fold()
      else
        inspect_row(actionable(row))
      end
    end, true),
    { buf = buf, silent = true, desc = "yap: open selected session" }
  )
  for key, split in pairs({ ["<C-w>v"] = "vsplit", ["<C-w>s"] = "split" }) do
    vim.keymap.set(
      "n",
      key,
      act(function(row)
        if row.path then
          harness().reveal_call(row.path, row.call, split)
        end
      end, true),
      { buf = buf, silent = true, desc = "yap: open transcript in new " .. split }
    )
  end
  vim.keymap.set("n", "Y", act(copy_bash_command), { buf = buf, silent = true, desc = "yap: copy bash command" })
  vim.keymap.set("n", "a", function()
    local row = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
    if row and row.owner and vim.api.nvim_buf_is_valid(row.owner) then
      M.toggle_auto_accept(row.owner)
    end
  end, { buf = buf, silent = true, desc = "yap: toggle per-session auto-accept" })
end

local timer = vim.uv.new_timer()
local function sync_timer()
  local visible = false
  for _, board in pairs(boards) do
    visible = visible or #vim.fn.win_findbuf(board.buf) > 0
  end
  if visible and work.refresh_needed() then
    timer:start(
      1000,
      1000,
      vim.schedule_wrap(function()
        M.touch()
      end)
    )
  else
    timer:stop()
  end
end
vim.api.nvim_create_autocmd({
  "BufWinEnter",
  "BufWinLeave",
  "BufDelete",
  "BufUnload",
  "WinClosed",
  "WinResized",
  "TabEnter",
}, {
  group = vim.api.nvim_create_augroup("YapGuardRefresh", { clear = true }),
  callback = function()
    M.request_refresh()
  end,
})

local refresh_pending = false
function M.request_refresh()
  if refresh_pending then
    return
  end
  refresh_pending = true
  vim.schedule(function()
    refresh_pending = false
    M.touch()
    vim.cmd.redraw()
  end)
end

local function restore_view(win, saved)
  local count = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
  local height = vim.api.nvim_win_get_height(win)
  local top = math.min(saved.topline, count)
  local function remaining(line)
    return vim.api.nvim_win_text_height(win, { start_row = line - 1, end_row = count - 1 }).all
  end
  local fits = remaining(1) <= height
  if fits then
    top = 1
  elseif remaining(top) < height then
    local low, high = 1, top
    while low < high do
      local mid = math.ceil((low + high) / 2)
      if remaining(mid) >= height then
        low = mid
      else
        high = mid - 1
      end
    end
    top = low
  end
  if top ~= saved.topline or fits then
    saved.topline, saved.topfill, saved.skipcol = top, 0, 0
  end
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview(saved)
  end)
end

--- Toggle Board from a session or any editing buffer.
function M.toggle(buf)
  local tab = vim.api.nvim_get_current_tabpage()
  for candidate, existing in pairs(boards) do
    for _, win in ipairs(vim.fn.win_findbuf(existing.buf)) do
      existing.saved_view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      if vim.api.nvim_win_get_tabpage(win) == tab then
        drawer.open_at(existing.buf, 1)
        sync_timer()
        return
      end
      drawer.close(existing.buf, candidate)
      buf = candidate
    end
  end
  local owner = harness().session_of(buf or vim.api.nvim_get_current_buf())
  local outside = not owner
  if outside then
    for candidate, board in pairs(boards) do
      if drawer.win_in_tab(board.buf) then
        owner = candidate
        break
      end
    end
    if not owner then
      local roots = work.rows()
      owner = roots[1] and roots[1].buf
    end
    if not owner then
      vim.notify("No open Yap sessions", vim.log.levels.INFO)
      return
    end
  end
  owner = board_owner(owner)
  local board = ensure_board(owner)
  local tail = not outside and drawer.win_in_tab(harness().tail_buffer(owner))
  local anchor = outside and vim.api.nvim_get_current_win() or tail or drawer.win_in_tab(owner)
  anchor = anchor or vim.api.nvim_get_current_win()
  local win = drawer.open_at(board.buf, drawer.half_screen(anchor), nil, tail and "above" or "below", anchor)
  if not win then
    return
  end
  vim.api.nvim_set_option_value("winbar", "%!v:lua.require'harness.ui.guard'.winbar()", { win = win, scope = "local" })
  vim.api.nvim_set_option_value(
    "statusline",
    "%!v:lua.require'harness.ui.guard'.statusline()",
    { win = win, scope = "local" }
  )
  render(board)
  install_keymaps(owner, board)
  vim.api.nvim_set_option_value("foldmethod", "manual", { win = win, scope = "local" })
  vim.api.nvim_set_option_value("foldenable", false, { win = win, scope = "local" })
  vim.api.nvim_set_option_value("signcolumn", "no", { win = win, scope = "local" })
  sync_timer()
  if board.saved_view then
    restore_view(win, vim.deepcopy(board.saved_view))
  else
    vim.api.nvim_win_set_cursor(win, { board.approval_line or board.root_lines[1] or 1, 0 })
    restore_view(win, vim.api.nvim_win_call(win, vim.fn.winsaveview))
  end
end

--- Auto-accept is session-lifetime only. Turning it on sweeps the session's
--- own parked request and every running subagent's, so a parent's auto-accept
--- covers the whole conversation it delegates.
function M.toggle_auto_accept(owner)
  owner = board_owner(owner)
  state.auto_accept[owner] = not state.auto_accept[owner] or nil
  if state.auto_accept[owner] then
    if state.pending_approvals[owner] then
      harness().answer_approval(owner, true, true)
    end
    local children = state.subagent_children[owner]
    if children then
      for _, child in pairs(children) do
        if vim.api.nvim_buf_is_valid(child) and state.pending_approvals[child] then
          harness().answer_approval(child, true, true)
        end
      end
    end
  end
  M.touch(owner)
end

--- Refresh every visible projection without changing the selected target.
function M.touch()
  for owner, board in pairs(boards) do
    local wins = vim.fn.win_findbuf(board.buf)
    if #wins > 0 then
      local selected = {}
      for _, win in ipairs(wins) do
        local saved = vim.api.nvim_win_call(win, vim.fn.winsaveview)
        local row = board.rows and board.rows[saved.lnum]
        selected[win] = {
          view = saved,
          key = row and row.key,
          offset = row and saved.lnum - board.key_lines[row.key] or 0,
        }
      end
      local parents = board.parents or {}
      local key_lines, changed = render(board)
      if changed then
        for _, win in ipairs(wins) do
          local selection = selected[win]
          local key = selection and selection.key
          while key and not key_lines[key] do
            key = parents[key]
          end
          local saved = selection.view
          local line = key and key_lines[key] or math.min(saved.lnum, vim.api.nvim_buf_line_count(board.buf))
          local col = saved.col
          if key and key == selection.key then
            local detail = board.rows[line + selection.offset]
            if detail and detail.key == key then
              line = line + selection.offset
            end
          end
          saved.topline = math.max(1, saved.topline + line - saved.lnum)
          saved.lnum, saved.col = line, col
          restore_view(win, saved)
        end
      else
        for _, win in ipairs(wins) do
          restore_view(win, selected[win].view)
        end
      end
    end
  end
  sync_timer()
end

return M
