local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")
vim.o.columns = 200
local function create(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_subagent_parent = parent
    work.remember(buf, parent)
  end
  return buf
end
local root = create("nav-root")
local child = create("nav-child", root)
local nested = create("nav-nested", child)
local other = create("nav-other")
guard.record_result(root, { tool = "bash", command = '{"command":"echo nav-history"}' }, true)
guard.toggle(root)
local board = guard.buf(root)
local board_win = vim.api.nvim_get_current_win()
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i
    end
  end
  error("missing " .. label)
end
local function select(label)
  vim.api.nvim_win_set_cursor(0, { row(label), 0 })
end
local function key(k)
  local map = vim.fn.maparg(k, "n", false, true)
  assert(map.buffer == 1, "navigation must be Board local")
  map.callback()
  if k == "]y" or k == "[y" then
    assert(vim.api.nvim_get_current_win() ~= board_win, "Board cycling did not open a transcript")
    local selected = vim.api.nvim_win_get_cursor(board_win)[1]
    local description =
      require("harness.model.frontmatter").parse(vim.api.nvim_buf_get_lines(0, 0, 200, false)).description
    assert(
      vim.api.nvim_buf_get_lines(board, selected - 1, selected, false)[1]:find(description, 1, true),
      "Board selection differs from opened transcript"
    )
    vim.api.nvim_set_current_win(board_win)
  end
end
local function at(label)
  assert(vim.api.nvim_win_get_cursor(0)[1] == row(label), "expected " .. label)
end
select("nav-root")
key("]y")
at("nav-child")
key("]y")
at("nav-nested")
key("]y")
at("nav-other")
key("]y")
at("nav-root")
key("[y")
at("nav-other")
select("Recent approvals")
key("<Tab>")
select("Allowed")
key("]y")
at("nav-other")
select("nav-child")
key("<Tab>")
select("nav-root")
key("]y")
at("nav-child")
key("]y")
at("nav-other")
-- Unloaded children remain inspectable but are not open-session jump targets.
vim.bo[child].modified = false
vim.api.nvim_buf_delete(child, { force = true })
guard.touch()
select("nav-root")
key("]y")
local selected = vim.api.nvim_get_current_line()
assert(not selected:find("nav-child", 1, true), "jump landed on unloaded child")
print("OK Board loaded-session navigation")
