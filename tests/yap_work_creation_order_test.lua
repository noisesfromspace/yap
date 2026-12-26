local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
th.load()
local state = require("harness.state")
local work = require("harness.ui.work")
local function make(name, date, parent)
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(b, "/work-order/" .. name .. "/session.md")
  vim.b[b].yap = true
  vim.b[b].yap_subagent_parent = parent
  local lines = { "---", "provider: mock", "model: m1", "description: " .. name }
  if date then
    lines[#lines + 1] = "created_at: " .. date
  end
  vim.list_extend(lines, { "---", "", "# @user", "task" })
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  state.sessions[b] = true
  return b
end
local root = make("root")
local old = make("old", "2026-12-01T10:00:00Z", root)
local newest = make("newest", "2026-12-02T10:00:00Z", root)
local tie = make("a-tie", "2026-12-02T10:00:00Z", root)
local unknown = make("unknown", nil, root)
local function check()
  local children = {}
  for _, n in ipairs(work.rows()[1].children) do
    if n.kind == "session" then
      children[#children + 1] = n.buf
    end
  end
  assert(vim.deep_equal(children, { tie, newest, old, unknown }), "siblings must sort newest-created then path")
end
check()
state.running[old] = { id = "running", started_at = vim.uv.now() }
check()
state.running[old] = nil
work.remember(newest, root)
vim.api.nvim_buf_delete(newest, { force = true })
check()
print("OK sibling creation order")
