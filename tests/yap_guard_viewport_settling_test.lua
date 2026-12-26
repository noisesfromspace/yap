local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
vim.o.lines, vim.o.columns = 60, 160
vim.o.laststatus = 2
local first = yap.new()
local second = yap.new()
for _, chat in ipairs({ first, second }) do
  for i = 1, 25 do
    guard.record_result(chat, { tool = "write", command = vim.json.encode({ path = "/tmp/" .. chat .. "-" .. i }) }, true)
  end
end
guard.toggle(first)
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local function locate(text)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(text, 1, true) then
      return i
    end
  end
  error("missing " .. text)
end
local function saved()
  return vim.api.nvim_win_call(win, vim.fn.winsaveview)
end
local function setview(line, top)
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ lnum = line, col = 12, topline = top })
  end)
end
local function toggle()
  vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
end
local function bottom_top()
  return math.max(1, vim.api.nvim_buf_line_count(buf) - vim.api.nvim_win_get_height(win) + 1)
end

-- A fitting Board must settle even when rendering leaves the text unchanged.
setview(2, 2)
guard.touch()
assert(saved().topline == 1, "fitting Board hid its first row")
vim.api.nvim_win_set_cursor(win, { locate("Recent approvals"), 0 })
toggle()
local first_heading = locate("Recent approvals")
local second_heading
for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
  if i > first_heading and line:find("Recent approvals", 1, true) then
    second_heading = i
    break
  end
end
assert(second_heading, "missing second history group")
vim.api.nvim_win_set_cursor(win, { second_heading, 0 })
toggle()
vim.api.nvim_win_set_height(win, 12)
local target = "/tmp/" .. second .. "-10"
local line = locate(target)
setview(line, line - 3)
local before = saved()
guard.touch()
assert(vim.deep_equal(saved(), before), "overflow refresh reset a deliberate scroll")

-- Collapsing the bottom group still overflows, but must fill the bottom edge.
toggle()
local after = saved()
assert(after.lnum == second_heading, "collapse lost its group heading")
assert(after.col == before.col, "collapse changed the cursor column")
assert(after.topline == bottom_top(), "overflow collapse left empty bottom space")

-- Height-only refreshes must settle without rewriting unchanged rows.
local tick = vim.api.nvim_buf_get_changedtick(buf)
vim.api.nvim_win_set_height(win, 20)
vim.api.nvim_exec_autocmds("WinResized", {})
th.wait_until(function()
  return saved().topline == bottom_top()
end, "resize did not settle the viewport", 1000, 1)
assert(vim.api.nvim_buf_get_changedtick(buf) == tick, "height-only resize rewrote Board")
assert(saved().lnum == after.lnum and saved().col == after.col, "resize moved selection")
vim.api.nvim_win_set_height(win, vim.api.nvim_buf_line_count(buf) + 2)
vim.api.nvim_exec_autocmds("WinResized", {})
th.wait_until(function()
  return saved().topline == 1
end, "resize-to-fit did not reveal the first row", 1000, 1)
assert(saved().lnum == after.lnum and saved().col == after.col, "resize-to-fit moved selection")
vim.api.nvim_win_set_height(win, 12)

-- Reopening a saved overflow view into a taller window applies the same clamp.
setview(after.lnum, bottom_top())
guard.toggle()
vim.o.lines = 90
guard.toggle(first)
win = vim.api.nvim_get_current_win()
assert(saved().topline == 1, "reopened fitting Board kept a stale topline")
assert(saved().lnum == after.lnum and saved().col == after.col, "reopen moved selection")

-- Collapse the remaining group from an interior row; every row now fits.
line = locate("/tmp/" .. first .. "-10")
setview(line, line - 3)
before = saved()
toggle()
after = saved()
assert(after.topline == 1, "fitting collapse hid available top rows")
assert(after.lnum == locate("Recent approvals"), "hidden selection did not fall back to its group")
assert(after.col == before.col, "fitting collapse changed column")
print("OK guard viewport settling")
