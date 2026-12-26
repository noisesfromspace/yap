local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local state = require("harness.state")
vim.o.lines = 40
local chat = yap.new()
for i = 1, 25 do
  guard.record_result(chat, { tool = "write", command = vim.json.encode({ path = "/tmp/target-" .. i }) }, true)
end
guard.toggle(chat)
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local function locate(target)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(target, 1, true) then
      return i
    end
  end
  error("missing " .. target)
end
local function saved()
  return vim.api.nvim_win_call(win, vim.fn.winsaveview)
end
assert(th.lines(buf):find("Recent approvals · 25", 1, true), "history heading has wrong count")
assert(not th.lines(buf):find("/tmp/target-", 1, true), "history must default hidden")
vim.api.nvim_win_set_cursor(win, { locate("Recent approvals · 25"), 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
local target = "/tmp/target-15"
local line = locate(target)
vim.api.nvim_win_call(win, function()
  vim.fn.winrestview({ lnum = line, col = 12, topline = line - 4 })
end)
local before = saved()
guard.record_result(chat, { tool = "write", command = '{"path":"/tmp/new-entry"}' }, false)
guard.touch()
local after = saved()
assert(th.lines(buf):find("Recent approvals · 26", 1, true), "update did not refresh history count")
assert(th.lines(buf):find("/tmp/new-entry", 1, true), "update lost history expansion")
assert(after.lnum == locate(target), "new history entry changed the selected call")
assert(after.col == before.col, "refresh changed cursor column")
assert(after.lnum - after.topline == before.lnum - before.topline, "refresh changed cursor screen row")
assert(vim.api.nvim_get_current_win() == win, "refresh changed focus")
local tick = vim.api.nvim_buf_get_changedtick(buf)
guard.touch()
assert(vim.deep_equal(saved(), after), "unchanged refresh changed viewport")
assert(vim.api.nvim_buf_get_changedtick(buf) == tick, "unchanged refresh rewrote text")

-- Blank separators and headers are not actionable, but still keep their position.
vim.api.nvim_win_set_cursor(win, { 2, 0 })
before = saved()
state.steer[chat] = "a status update"
guard.touch()
after = saved()
assert(after.lnum == 2 and after.col == 0, "status update jumped off blank separator")
assert(after.topline == before.topline, "status update scrolled blank selection")
print("OK guard viewport")
