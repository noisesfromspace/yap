local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local audit = require("harness.client.audit")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns = 200
vim.o.lines = 60
vim.o.laststatus = 2
vim.o.hidden = true

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_subagent_parent = parent
    require("harness.ui.work").remember(buf, parent)
  end
  return buf
end
local root = session("visibility-root")
local child = session("visibility-child", root)
local other = session("visibility-other")
-- A nonzero left edge detects help accidentally anchored to the editor/cursor.
vim.cmd("belowright vnew")
local editing = vim.api.nvim_get_current_win()
local scratch = vim.api.nvim_get_current_buf()
local tab = vim.api.nvim_get_current_tabpage()
guard.toggle(root)
local board = guard.buf(root)
local win = vim.api.nvim_get_current_win()
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i, line
    end
  end
  error("missing row: " .. label .. "\n" .. th.lines(board))
end
local function row_text(label)
  local _, text = row(label)
  return text
end
local function select(label, col)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { row(label), col or 0 })
end
local function selected(label, col)
  local cursor = vim.api.nvim_win_get_cursor(win)
  assert(cursor[1] == row(label) and cursor[2] == (col or 0), "refresh lost selected row/column: " .. label)
end
local function floats()
  local result = {}
  for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(candidate).relative ~= "" then
      result[#result + 1] = candidate
    end
  end
  return result
end

select("visibility-other", 4)
local original_cursor = vim.api.nvim_win_get_cursor(win)
local help_root = vim.fn.tempname()
vim.fn.mkdir(help_root .. "/doc", "p")
vim.fn.writefile(vim.fn.readfile(th.ROOT .. "/doc/yap.txt"), help_root .. "/doc/yap.txt")
vim.cmd("helptags " .. vim.fn.fnameescape(help_root .. "/doc"))
vim.opt.runtimepath:prepend(help_root)
key("?")
local help_win = vim.api.nvim_get_current_win()
assert(vim.bo.buftype == "help", "? did not open Vim help")
assert(#floats() == 0, "? opened an overlay")
assert(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == board, "help replaced Guard")
local help_buf = vim.api.nvim_get_current_buf()
assert(vim.api.nvim_get_current_line():find("yap%-board%-shortcuts"), "help opened at wrong tag")
state.steer[child] = "next instruction"
guard.touch()
assert(vim.api.nvim_get_current_win() == help_win, "refresh stole focus from docs")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), original_cursor), "help moved Guard selection")
vim.cmd.close()
select("visibility-other", 4)
state.steer[child] = nil

-- Visibility never replaces the status glyph.
vim.api.nvim_win_set_buf(editing, root)
state.awaiting[root] = true
guard.touch()
assert(
  row_text("visibility-root"):find(yap.config.icons.waiting, 1, true) == 1,
  "visible session hides reply-needed state"
)
state.running[root] = { id = "visible-running", started_at = vim.uv.now() }
guard.touch()
assert(
  row_text("visibility-root"):find(require("harness.ui.picker").glyphs().running, 1, true) == 1,
  "visibility replaced running status"
)
state.running[root], state.awaiting[root] = nil, nil
vim.api.nvim_win_set_buf(editing, vim.api.nvim_create_buf(true, false))
guard.touch()

local function visible(label)
  local line, text = row(label)
  local marks = vim.api.nvim_buf_get_extmarks(
    board,
    vim.api.nvim_create_namespace("yap.guard.hl"),
    { line - 1, 0 },
    { line - 1, -1 },
    { details = true }
  )
  local accented = false
  for _, mark in ipairs(marks) do
    local detail = mark[4]
    assert(not detail.sign_text, "visibility must not emit a sign")
    if detail.hl_group == "YapGuardVisible" then
      local start = assert(text:find(label, 1, true)) - 1
      assert(mark[3] == start, "visibility underline must start at the description")
      assert(
        detail.end_row == line - 1 and detail.end_col == start + #label,
        "visibility underline must cover only the description"
      )
      accented = true
    end
  end
  assert(vim.wo[win].signcolumn == "no", "Guard reserves a sign column")
  local hl = vim.api.nvim_get_hl(0, { name = "YapGuardVisible", link = false })
  assert(hl.underline and not hl.bold and not hl.fg, "visibility must only add underline")
  return accented
end
local function visibility(r, c, o)
  th.wait_until(function()
    return visible("visibility-root") == r and visible("visibility-child") == c and visible("visibility-other") == o
  end, "wrong visibility title highlights: " .. th.lines(board), 2000, 20)
  selected("visibility-other", 4)
end
select("visibility-other", 4)
guard.touch()
assert(not th.lines(board):find("Earlier subagents", 1, true), "loaded children must not form an Earlier group")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_set_buf(editing, root)
visibility(true, false, false)
assert(not row_text("visibility-root"):find(" · visible", 1, true), "visibility must not widen the state column")
vim.api.nvim_win_set_buf(editing, child)
visibility(false, true, false)
assert(not row_text("visibility-child"):find(" · visible", 1, true), "visibility must not add row text")

-- Multiple visible transcripts are marked, regardless of which window has focus.
vim.api.nvim_set_current_win(editing)
vim.cmd("belowright split")
local second_transcript = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(second_transcript, other)
select("visibility-other", 4)
visibility(false, true, true)
vim.api.nvim_win_set_buf(editing, root)
visibility(true, false, true)
vim.api.nvim_win_close(second_transcript, true)
vim.api.nvim_win_set_buf(editing, child)
visibility(false, true, false)

-- A real colourscheme reset must retain the visibility underline.
vim.cmd("colorscheme default")
local visible_hl = vim.api.nvim_get_hl(0, { name = "YapGuardVisible", link = false })
assert(visible_hl.underline, "colourscheme reset cleared the visibility underline")
visibility(false, true, false)

-- A parent's inherited approval status must not inherit the child's visibility.
state.pending_approvals[child] = { id = "visible-child", tool = "bash", command = '{"command":"echo child"}' }
guard.touch()
visibility(false, true, false)
assert(
  row_text("visibility-root"):find(yap.config.icons.approval, 1, true) == 1,
  "parent did not aggregate child's approval glyph"
)
assert(not row_text("visibility-root"):find("Needs you", 1, true), "approval state must remain glyph-only")
assert(
  row_text("visibility-child"):find(yap.config.icons.approval, 1, true),
  "visible child hid its pending approval behind a circle"
)
vim.api.nvim_win_set_buf(editing, root)
visibility(true, false, false)
assert(
  row_text("visibility-root"):find(yap.config.icons.approval, 1, true) == 1,
  "visible parent hid inherited approval behind a circle"
)

state.pending_approvals[child] = nil
guard.touch()

-- Owner-linked auxiliary windows do not count as transcript windows.
select("visibility-child")
vim.api.nvim_win_set_buf(editing, scratch)
key("t")
local tail_win = vim.api.nvim_get_current_win()
assert(vim.api.nvim_get_current_buf() == yap.tail_buffer(child), "test did not open child's tail")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_close(tail_win, true)
select("visibility-child")
key("s")
local scratch_win = vim.api.nvim_get_current_win()
assert(vim.api.nvim_get_current_buf() == vim.b[child].yap_scratch, "test did not open child's scratch")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_close(scratch_win, true)

-- A transcript in a float or another tab does not mark the current tab.
local transcript_float =
  vim.api.nvim_open_win(root, false, { relative = "editor", row = 1, col = 1, width = 30, height = 5 })
visibility(false, false, false)
vim.api.nvim_win_close(transcript_float, true)
vim.cmd("tabnew")
local other_tab = vim.api.nvim_get_current_tabpage()
vim.api.nvim_set_current_buf(other)
vim.api.nvim_set_current_tabpage(tab)
visibility(false, false, false)
-- Show the same board in the other tab to exercise TabEnter in both directions.
vim.api.nvim_set_current_tabpage(other_tab)
vim.cmd("belowright split")
local other_board_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(other_board_win, board)
th.wait_until(function()
  return visible("visibility-other")
end, "TabEnter did not mark other-tab transcript", 2000, 20)
assert(not visible("visibility-root") and not visible("visibility-child"), "TabEnter marked hidden transcripts")
vim.api.nvim_set_current_tabpage(tab)
visibility(false, false, false)

-- Closing a displayed transcript clears its highlight without touching Guard selection.
vim.api.nvim_set_current_win(editing)
vim.cmd("belowright split")
local transcript_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(transcript_win, root)
select("visibility-other", 4)
visibility(true, false, false)
vim.api.nvim_win_close(transcript_win, true)
visibility(false, false, false)
print("OK Guard help lifetime and transcript visibility")
