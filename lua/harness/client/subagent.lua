local M = {}

local state = require("harness.state")
local frontmatter = require("harness.model.frontmatter")
local config = require("harness.config")
local paths = require("harness.path")
local document = require("harness.model.document")
local structure = require("harness.model.structure")
local audit = require("harness.client.audit")

local function harness()
  return require("harness")
end

local subagent_children = state.subagent_children
local subagent_done = state.subagent_done
local errors = state.errors
local servers = state.servers

local function subagent_result(parent, id, child, child_path, reply)
  return function(success)
    local children = subagent_children[parent]
    if children then
      children[id] = nil
      if next(children) == nil then
        subagent_children[parent] = nil
        state.live[parent] = nil
      end
    end
    -- The child is done: drop its per-child activity state and flush any
    -- partial mirrored tail line. Other children keep running, so the
    -- parent's shared live badge clears only when the last child finishes.
    for _, key in ipairs({ "subagent_since", "subagent_phase", "subagent_last_signal" }) do
      local by_parent = state[key][parent]
      if by_parent then
        by_parent[id] = nil
        if next(by_parent) == nil then
          state[key][parent] = nil
        end
      end
    end
    audit.flush_tail(parent, id)
    local pending = state.subagent_pending[parent]
    if pending then
      pending[id] = nil
      if next(pending) == nil then
        state.subagent_pending[parent] = nil
      end
    end
    local result = "error: " .. (errors[child] or "subagent stopped without a result")
    if success then
      -- Reuse the transcript parser for headings and marker regions, including
      -- fences in tool output. Only the last assistant message is returned.
      local lines = vim.api.nvim_buf_get_lines(child, 0, -1, false)
      result = table.concat(structure.last_answer(lines), "\n")
      if result == "" then
        result = "error: subagent returned no final answer"
        success = false
      end
    end
    reply("Session: [" .. child_path .. "](" .. child_path .. ")\n" .. result)
  end
end

--- Handle a `subagent_request` event: create a child session with its own
--- system prompt and task.
function M.start(parent, ev)
  local child_path
  local function write(payload)
    local process = servers[parent]
    if process then
      process:write(vim.json.encode(payload) .. "\n")
    end
  end
  local function reply(text)
    local payload = { type = "subagent_result", id = ev.id, result = text }
    if child_path then
      payload.path = child_path
    end
    write(payload)
  end
  if type(ev.task) ~= "string" or ev.task:match("^%s*$") then
    reply("error: invalid subagent request")
    return
  end
  -- A per-call `model` runs the child on a combo the parent picked. Only a
  -- full provider/model pair is accepted, as returned by the `models` tool.
  -- Validated before the session is created so a typo costs nothing.
  local override_provider, override_model
  if type(ev.model) == "string" and ev.model ~= "" then
    override_provider, override_model = config.parse_combo(ev.model)
    if not override_provider then
      reply("error: invalid subagent model '" .. ev.model .. "': expected provider/model (see the models tool)")
      return
    end
  end
  if type(ev.system) ~= "string" or not ev.system:match("%S") then
    reply("error: subagent requires a system prompt")
    return
  end
  local name = (type(ev.name) == "string" and ev.name:match("%S") and ev.name) or "subagent"
  local provider, model = config.current_combo(parent)
  if override_provider then
    provider, model = override_provider, override_model
  end
  local allowed = ev.tools
  if type(allowed) ~= "table" or #allowed == 0 then
    reply("error: subagent requires a nonempty tools list chosen by the caller")
    return
  end
  local parent_fm = frontmatter.parse(vim.api.nvim_buf_get_lines(parent, 0, -1, false))
  local parent_tools = parent_fm and parent_fm.tools
  local permitted = {}
  if parent_tools then
    for _, name in ipairs(parent_tools) do
      permitted[name] = true
    end
  end
  local seen = {}
  for _, name in ipairs(allowed) do
    if type(name) ~= "string" or not name:match("^[%w_%-]+$") or name == "subagent" or seen[name] then
      reply("error: invalid subagent tool " .. tostring(name))
      return
    end
    if parent_tools and #parent_tools > 0 and not permitted[name] then
      reply("error: subagent tool " .. name .. " is not permitted by the parent")
      return
    end
    seen[name] = true
  end
  local parent_path = vim.b[parent].yap_path
  local dir = paths.session_dir(vim.b[parent].yap_project_cwd or vim.fn.getcwd())
  child_path = require("harness.client.subagent_names").new_path(
    paths.child_session_dir(dir, parent_path),
    paths.session_name(parent_path)
  )
  local ok, child = pcall(harness().new, {
    path = child_path,
    system = ev.system,
    agent = name,
    provider = provider,
    model = model,
    tools = allowed,
    hidden = true,
  })
  if not ok then
    reply("error: cannot create subagent: " .. tostring(child))
    return
  end
  document.append_text(child, ev.task)
  vim.b[child].yap_subagent_parent = parent
  vim.b[child].yap_subagent_id = ev.id
  vim.b[child].yap_subagent_task = ev.task
  require("harness.ui.work").remember(child, parent)
  frontmatter.update(child, { subagent_parent = vim.fn.fnamemodify(parent_path, ":h") })
  require("harness.session").save(child)
  -- Confirm the child path immediately: the parent's serve process records it
  -- so a later timeout or cancellation can still point at the recoverable
  -- session. A result-only reply follows when the child finishes.
  write({ type = "subagent_result", id = ev.id, path = child_path })
  local children = subagent_children[parent] or {}
  children[ev.id] = child
  subagent_children[parent] = children
  local since = state.subagent_since[parent] or {}
  state.subagent_since[parent] = since
  local phase = state.subagent_phase[parent] or {}
  state.subagent_phase[parent] = phase
  local pending = state.subagent_pending[parent] or {}
  state.subagent_pending[parent] = pending
  local signal = state.subagent_last_signal[parent] or {}
  state.subagent_last_signal[parent] = signal
  since[ev.id] = vim.uv.now()
  phase[ev.id] = nil
  pending[ev.id] = ""
  signal[ev.id] = 0
  subagent_done[child] = subagent_result(parent, ev.id, child, child_path, reply)
  harness().send(child)
end

--- Stop delegated work when its parent is unloaded.
function M.close_children(parent)
  subagent_children[parent] = nil
  for _, child in ipairs(vim.api.nvim_list_bufs()) do
    if child ~= parent and vim.b[child].yap and vim.b[child].yap_subagent_parent == parent then
      -- A closed parent cannot receive late results.
      subagent_done[child] = nil
      harness().stop(child)
    end
  end
end

return M
