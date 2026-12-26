local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local fm = require("harness.model.frontmatter")
vim.o.hidden = true
vim.o.columns, vim.o.lines, vim.o.laststatus = 200, 60, 2

local function session(title, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = title })
  if parent then
    vim.b[buf].yap_agent = title
    vim.b[buf].yap_subagent_parent = parent
  end
  return buf
end
local a = session("singleton-alpha")
local first = session("first-child", a)
local nested = session("nested-child", first)
local last = session("last-child", a)
fm.update(first, { created_at = "2026-12-02T10:00:00Z" })
fm.update(last, { created_at = "2026-12-01T10:00:00Z" })
local b = session("singleton-beta")
local tab_a = vim.api.nvim_get_current_tabpage()
local editing_a = vim.api.nvim_get_current_win()
local ordinary = vim.api.nvim_get_current_buf()
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function row(board, title)
  for i, text in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    assert(text ~= "", "Guard must never render a blank separator")
    if text:find(title, 1, true) then
      return i, text
    end
  end
end
local function visible(expected, tab)
  local wins = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.fn.bufname(buf):match("^Yap Board #") then
      wins[#wins + 1] = win
    end
  end
  assert(#wins == (expected and 1 or 0), "Guard is not a global singleton")
  if expected then
    local win = wins[1]
    assert(vim.api.nvim_win_get_buf(win) == expected, "wrong persistent owner buffer")
    assert(vim.api.nvim_win_get_tabpage(win) == tab, "Guard stayed in the old tab")
    assert(vim.wo[win].signcolumn == "no", "Guard reserves a sign gutter")
    return win
  end
end
local function select(board, title, col)
  vim.api.nvim_win_set_cursor(0, { assert(row(board, title), "missing " .. title), col or 0 })
end
local function selection(board, title, col)
  assert(
    vim.deep_equal(vim.api.nvim_win_get_cursor(0), { assert(row(board, title)), col }),
    "reopen lost selected row/column"
  )
end

guard.toggle(a)
local board_a = guard.buf(a)
assert(not vim.bo[board_a].buflisted, "Guard entered the buffer list on creation")
vim.bo[board_a].buflisted = true
assert(not vim.bo[board_a].buflisted, "Guard was promoted into the buffer list")
visible(board_a, tab_a)
assert(not row(board_a, "Earlier subagents"), "loaded descendants entered Earlier")
local _, first_text = row(board_a, "first-child")
assert(row(board_a, "nested-child"), "missing expanded nested child:\n" .. th.lines(board_a))
local _, nested_text = row(board_a, "nested-child")
local _, last_text = row(board_a, "last-child")
assert(
  first_text:find("├─ " .. yap.config.icons.idle .. " first-child", 1, true),
  "non-last child lacks branch connector"
)
assert(
  nested_text:find("│  └─ " .. yap.config.icons.idle .. " nested-child", 1, true),
  "nested child lacks ancestor rail and end connector"
)
assert(last_text:find("└─ " .. yap.config.icons.idle .. " last-child", 1, true), "last child lacks end connector")
for _, text in ipairs(vim.api.nvim_buf_get_lines(board_a, 0, -1, false)) do
  assert(text ~= "", "Guard has a blank separator")
  if text:find("─", 1, true) then
    assert(text:find("─ " .. yap.config.icons.idle .. " ", 1, true), "child status must follow connector")
    assert(text:find(yap.config.icons.idle, 1, true) > 1, "child status leaked into root status column")
  else
    assert(text:find(yap.config.icons.idle, 1, true) == 1, "configured idle glyph must lead root rows")
  end
  assert(not text:find("Idle", 1, true), "idle state word must not appear in session rows")
end
select(board_a, "singleton-alpha")
key("<Tab>")
assert(not row(board_a, "first-child"), "collapse left descendants visible")
select(board_a, "singleton-beta", 6)

-- Invoking from a different session closes A, without creating B's projection.
vim.api.nvim_set_current_win(editing_a)
vim.api.nvim_win_set_buf(editing_a, b)
guard.toggle(b)
visible(nil)
assert(guard.buf(b) == nil, "same-tab close created an unrelated owner buffer")
assert(vim.api.nvim_get_current_buf() == b, "same-tab close replaced the invoking transcript")
guard.toggle(a)
assert(guard.buf(a) == board_a, "reopen recreated A buffer")
selection(board_a, "singleton-beta", 6)
assert(not row(board_a, "first-child"), "reopen forgot root collapse")

-- An ordinary editing window closes the same visible singleton too.
vim.api.nvim_set_current_win(editing_a)
vim.api.nvim_win_set_buf(editing_a, ordinary)
guard.toggle()
visible(nil)
assert(
  vim.api.nvim_get_current_win() == editing_a and vim.api.nvim_get_current_buf() == ordinary,
  "ordinary toggle disturbed editing window"
)
guard.toggle(a)
selection(board_a, "singleton-beta", 6)

-- Toggling from another tab moves the existing projection, not its owner state.
vim.cmd("tabnew")
local tab_b = vim.api.nvim_get_current_tabpage()
local editing_b = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_buf(b)
guard.toggle(b)
visible(board_a, tab_b)
selection(board_a, "singleton-beta", 6)
assert(not row(board_a, "first-child"), "tab move expanded the collapsed root")
assert(guard.buf(b) == nil, "tab move created a second owner projection")
vim.api.nvim_set_current_tabpage(tab_a)
guard.toggle()
visible(board_a, tab_a)
selection(board_a, "singleton-beta", 6)
assert(not row(board_a, "first-child"), "return tab move forgot collapse")

-- With no visible Guard a different owner still gets its own persistent buffer.
guard.toggle(b)
visible(nil)
vim.api.nvim_set_current_win(editing_a)
vim.api.nvim_win_set_buf(editing_a, b)
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b and board_b ~= board_a, "owners lost independent persistent buffers")
visible(board_b, tab_a)
assert(not row(board_b, "Earlier subagents"), "B grouped loaded descendants")
assert(row(board_b, "first-child"), "A collapse leaked into B projection")
select(board_b, "last-child", 3)
guard.toggle(first) -- a child of A must still close visible B
visible(nil)
guard.toggle(b)
selection(board_b, "last-child", 3)
guard.toggle()
visible(nil)
guard.toggle(a)
selection(board_a, "singleton-beta", 6)
assert(not row(board_a, "first-child"), "B reopen changed A collapse")
assert(vim.api.nvim_win_is_valid(editing_b), "tab move destroyed ordinary editing window")
guard.toggle()
visible(nil)

-- Moving Guard must stay in the invoking tab even if its owner is visible elsewhere.
vim.api.nvim_set_current_tabpage(tab_b)
vim.api.nvim_set_current_win(editing_b)
guard.toggle(b)
visible(board_b, tab_b)
selection(board_b, "last-child", 3)
vim.api.nvim_set_current_tabpage(tab_a)
vim.api.nvim_set_current_win(editing_a)
vim.api.nvim_win_set_buf(editing_a, ordinary)
guard.toggle()
visible(board_b, tab_a)
selection(board_b, "last-child", 3)
print("OK Guard singleton tabs and persistent selection")
