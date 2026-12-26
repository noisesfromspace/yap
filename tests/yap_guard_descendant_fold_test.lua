local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local root = vim.fn.tempname()
local yap = th.boot({ plugin = true, sessions_dir = root, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.laststatus = 180, 60, 2

local parent = yap.new({ provider = "mock", model = "m1", hidden = true })
fm.update(parent, { description = "fold-parent" })
local parent_path = require("harness.session").display_path(parent)
local function saved(label, owner_path)
  local path = vim.fn.fnamemodify(parent_path, ":h") .. "-" .. label .. "/session.md"
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile({
    "---",
    "provider: mock",
    "model: m1",
    "agent: " .. label,
    "subagent_parent: " .. vim.fn.fnamemodify(owner_path, ":h"),
    "---",
    "",
    "# @user",
    "task",
    "",
    "# @assistant",
    "done",
  }, path)
  return path
end
saved("saved-leaf", parent_path)
local branch_path = saved("saved-branch", parent_path)
saved("nested-leaf", branch_path)
work.forget(parent)
work.discover(parent)
for i = 1, 12 do
  local child = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(child, { description = "current-child-" .. i })
  vim.b[child].yap_subagent_parent = parent
  work.remember(child, parent)
end
for i = 1, 8 do
  guard.record_result(parent, { tool = "bash", command = vim.json.encode({ command = "history-" .. i }) }, true)
end
guard.toggle(parent)
local buf, win = guard.buf(parent), vim.api.nvim_get_current_win()
local function locate(label, last)
  local found
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(label, 1, true) then
      found = i
      if not last then
        break
      end
    end
  end
  return found
end
local function select(label, last)
  vim.api.nvim_win_set_cursor(win, { assert(locate(label, last), "missing " .. label .. "\n" .. th.lines(buf)), 3 })
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function view()
  return vim.api.nvim_win_call(win, vim.fn.winsaveview)
end
local function collapse_from(label, heading, keys, hidden)
  select(label)
  local line = vim.api.nvim_win_get_cursor(win)[1]
  vim.fn.winrestview({ lnum = line, col = 3, topline = line - 4 })
  local before = view()
  key(keys)
  local after = view()
  assert(after.lnum == locate(heading), "collapse did not select nearest heading")
  assert(after.col == before.col, "collapse changed cursor column")
  local wanted_top = math.max(1, before.topline + after.lnum - before.lnum)
  local last_top = math.max(1, vim.api.nvim_buf_line_count(buf) - vim.api.nvim_win_get_height(win) + 1)
  assert(after.topline == math.min(wanted_top, last_top), "collapse did not settle viewport")
  assert(vim.api.nvim_get_current_win() == win, "collapse changed focus")
  assert(not locate(hidden), "collapse left descendants visible")
  guard.touch()
  assert(vim.deep_equal(view(), after), "refresh lost collapsed selection or viewport")
end

select("current-child-1")
local leaf_lines, leaf_view = th.lines(buf), view()
key("<Tab>")
assert(th.lines(buf) == leaf_lines and vim.deep_equal(view(), leaf_view), "ungrouped leaf Tab changed root")
key("za")
assert(th.lines(buf) == leaf_lines and vim.deep_equal(view(), leaf_view), "ungrouped leaf za changed root")

select("Recent approvals")
key("<Tab>")
collapse_from("history-5", "Recent approvals", "<Tab>", "history-")
key("za")
collapse_from("history-7", "Recent approvals", "za", "history-")

select("Earlier subagents · 2")
key("<Tab>")
collapse_from("saved-leaf", "Earlier subagents · 2", "<Tab>", "saved-leaf")
key("za")
collapse_from("saved-leaf", "Earlier subagents · 2", "za", "saved-leaf")
key("<Tab>")
select("Earlier subagents · 1")
key("<Tab>")
collapse_from("nested-leaf", "Earlier subagents · 1", "<Tab>", "nested-leaf")
assert(locate("saved-branch") and locate("saved-leaf"), "nested collapse closed outer Earlier")
key("za")
collapse_from("nested-leaf", "Earlier subagents · 1", "za", "nested-leaf")

-- A saved session with its own descendants toggles itself before its enclosing Earlier group.
select("saved-branch")
key("<Tab>")
assert(not locate("Earlier subagents · 1") and locate("saved-leaf"), "own expandable session lost priority")
key("za")
assert(locate("Earlier subagents · 1"), "session did not reopen its own children")

-- Root folding still hides its branches; reopening retains each group's expansion choice.
select("fold-parent")
key("<Tab>")
assert(not locate("Earlier subagents") and not locate("Recent approvals"), "root did not collapse")
key("za")
assert(locate("saved-leaf") and locate("Earlier subagents · 1"), "root lost Earlier expansion")
assert(not locate("history-") and not locate("nested-leaf"), "root lost nested collapsed choices")

state.pending_approvals[parent] = {
  id = "pending-detail",
  tool = "bash",
  command = vim.json.encode({ command = "echo first\necho second" }),
  reason = "approval required",
}
guard.touch()
select("fold-parent")
local before = vim.api.nvim_buf_line_count(buf)
key("<Tab>")
assert(vim.api.nvim_buf_line_count(buf) > before and locate("saved-leaf"), "pending expansion collapsed session")
select("echo second", true)
key("za")
assert(
  vim.api.nvim_buf_line_count(buf) == before and locate("saved-leaf"),
  "pending detail did not toggle its approval"
)
assert(vim.api.nvim_win_get_cursor(win)[1] == locate("fold-parent"), "pending detail did not return to summary")
vim.fn.delete(root, "rf")
print("OK Guard descendant folds, nearest ancestry, viewport and pending-detail priority")
