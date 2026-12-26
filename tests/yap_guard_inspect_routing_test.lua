local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local state = require("harness.state")
vim.o.lines = 60
vim.o.columns = 180
vim.o.hidden = true

local transcript = yap.new({ provider = "mock", model = "m1", hidden = true })
vim.api.nvim_buf_set_lines(transcript, 0, -1, false, {
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"repeat","name":"bash","arguments":{}} -->',
  "first",
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"repeat","name":"bash","arguments":{}} -->',
  "second",
  "<!-- /yap:tool -->",
  "",
  "# @user",
  "",
})
local path = vim.b[transcript].yap_path
state.last_tool_call[transcript] = { id = "repeat", occurrence = 2 }
state.pending_approvals[transcript] = {
  id = "parked",
  tool = "bash",
  reason = "inspect-routing",
  command = '{"command":"echo test"}',
}
state.running[transcript] = { paused_follow = {} }

-- Keep an earlier transcript window visible: Inspect must not jump to it.
local visible = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_buf(transcript)
vim.cmd("vnew")
local older = vim.api.nvim_get_current_win()
vim.cmd("vnew")
local latest = vim.api.nvim_get_current_win()
guard.toggle(transcript)
local board = guard.buf(transcript)
local board_win = vim.api.nvim_get_current_win()
local function inspect()
  vim.api.nvim_set_current_win(board_win)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find("$ echo test", 1, true) then
      vim.api.nvim_win_set_cursor(board_win, { i, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mtx", false)
      return
    end
  end
  error("approval row missing")
end
local function check(win)
  assert(vim.api.nvim_get_current_win() == win, "Inspect chose the wrong editing window")
  assert(vim.api.nvim_win_get_buf(win) == transcript, "Inspect did not show transcript")
  assert(vim.api.nvim_win_get_cursor(win)[1] == 7, "Inspect did not jump to second occurrence in target")
  assert(state.running[transcript].paused_follow[win], "Inspect did not pause target follow")
  assert(
    vim.api.nvim_win_is_valid(board_win) and vim.api.nvim_win_get_buf(board_win) == board,
    "Inspect replaced or closed Guard"
  )
end
vim.api.nvim_win_set_cursor(visible, { 1, 0 })

-- Visiting utilities must not forget the last normal editing window.
vim.api.nvim_set_current_win(latest)
vim.cmd("belowright new")
local utility = vim.api.nvim_get_current_win()
vim.bo.buftype = "nofile"
vim.b.yap_owner = transcript
vim.api.nvim_set_current_win(latest)
vim.api.nvim_set_current_win(utility)
inspect()
check(latest)
assert(vim.api.nvim_win_get_cursor(visible)[1] == 1, "Inspect moved the other transcript view")

-- A deleted destination falls back to the last surviving normal window.
vim.api.nvim_set_current_win(older)
vim.api.nvim_set_current_win(latest)
vim.api.nvim_set_current_win(board_win)
vim.api.nvim_win_close(latest, true)
inspect()
check(older)

-- No normal window in this tab: create one above Guard, not in another tab.
vim.cmd("tabnew")
local other_tab_win = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_win(board_win)
vim.api.nvim_win_close(older, true)
vim.api.nvim_win_close(visible, true)
inspect()
local created = vim.api.nvim_get_current_win()
check(created)
assert(created ~= utility and created ~= other_tab_win, "Inspect reused a utility or another tab")
assert(vim.bo[vim.api.nvim_win_get_buf(created)].buftype == "", "fallback is not normal")
assert(
  vim.api.nvim_win_get_position(created)[1] < vim.api.nvim_win_get_position(board_win)[1],
  "fallback split is not above Guard"
)

-- Outside Guard the existing focus-an-already-visible-transcript behavior stays intact.
vim.cmd("vnew")
local ordinary = vim.api.nvim_get_current_win()
yap.reveal_call(path, { id = "repeat", occurrence = 1 })
assert(
  vim.api.nvim_get_current_win() == created and vim.api.nvim_win_get_cursor(created)[1] == 3,
  "non-Guard reveal behavior changed"
)
assert(vim.api.nvim_win_get_buf(ordinary) ~= transcript, "general reveal replaced ordinary buffer")

-- Disk reads happen only after leaving Guard for the editing destination.
local disk_path = vim.fn.fnamemodify(path, ":h") .. "/inspect-disk.md"
vim.fn.writefile({ "# @user", "", "from disk" }, disk_path)
local read_in
vim.api.nvim_create_autocmd("BufReadPre", {
  pattern = disk_path,
  once = true,
  callback = function()
    read_in = vim.api.nvim_get_current_win()
  end,
})
vim.api.nvim_set_current_win(ordinary)
vim.api.nvim_set_current_win(board_win)
yap.reveal_call(disk_path)
assert(
  read_in == ordinary and vim.api.nvim_get_current_win() == ordinary,
  "disk transcript loaded before focusing destination"
)
assert(vim.api.nvim_win_get_buf(board_win) == board, "disk load replaced Guard")
-- i deliberately replaces Board rather than choosing an editing destination.
vim.api.nvim_set_current_win(board_win)
local count = #vim.api.nvim_tabpage_list_wins(0)
local key = vim.fn.maparg("i", "n", false, true)
assert(type(key.callback) == "function", "missing local inspect replacement")
key.callback()
assert(vim.api.nvim_get_current_win() == board_win, "i moved to another window")
assert(vim.api.nvim_win_get_buf(board_win) == transcript, "i did not replace Board")
assert(vim.api.nvim_win_get_cursor(board_win)[1] == 7, "i did not reveal the pending call")
assert(#vim.api.nvim_tabpage_list_wins(0) == count, "i created a split")
assert(not guard.is_visible(), "Board still visible after replacement")
state.running[transcript] = nil
print("OK Guard inspect routing")
