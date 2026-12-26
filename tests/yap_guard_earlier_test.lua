local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local root = vim.fn.tempname()
local yap = th.boot({ plugin = true, sessions_dir = root, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.laststatus = 180, 60, 2

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_agent = label
    vim.b[buf].yap_subagent_parent = parent
    work.remember(buf, parent)
  end
  return buf
end
local parent = session("earlier-parent-session")
state.running[parent] = { started_at = 100 }
local parent_path = require("harness.session").display_path(parent)
local function saved(label)
  local path = vim.fn.fnamemodify(parent_path, ":h") .. "-" .. label .. "/session.md"
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile({
    "---",
    "provider: mock",
    "model: m1",
    "agent: " .. label,
    "subagent_parent: " .. vim.fn.fnamemodify(parent_path, ":h"),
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
local old_path, selected_path = saved("old"), saved("selected")
work.forget(parent)
work.discover(parent)
local loaded = session("loaded", parent)
local active = session("busy", parent)
local failed = session("fault", parent)
local approval = session("ask", parent)
for _, child in ipairs({ loaded, active, failed, approval }) do
  state.awaiting[child] = true
end
state.running[active] = { started_at = 100 }
state.errors[failed] = "child failed"
state.pending_approvals[approval] = { id = "parked", tool = "bash", command = '{"command":"echo parked"}' }
guard.toggle(parent)
local board = guard.buf(parent)
local win = vim.api.nvim_get_current_win()
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i, line
    end
  end
end
local function select(label, col)
  vim.api.nvim_win_set_cursor(win, { assert(row(label), "missing " .. label .. "\n" .. th.lines(board)), col or 0 })
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
assert(row("loaded"), "spawned finished child was hidden")
assert(not row("old") and not row("selected"), "saved children must start collapsed")
assert(row("Earlier subagents · 2"), "saved children did not form an Earlier group")
assert(vim.fn.bufnr(old_path) == -1 and vim.fn.bufnr(selected_path) == -1, "discovery loaded saved children")
select("loaded", 3)
for _, turn in ipairs({ false, { started_at = 200 }, false, { started_at = 300 } }) do
  state.running[parent] = turn or nil
  guard.touch()
  assert(row("loaded") and row("Earlier subagents · 2"), "parent lifecycle aged a loaded child")
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { assert(row("loaded")), 3 }), "refresh moved selected child")
  for _, label in ipairs({ "busy", "fault", "ask", "echo parked" }) do
    assert(row(label), "Earlier group hid attention-needed work: " .. label)
  end
end
select("earlier-parent-session")
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = board })
guard.touch()
assert(row("loaded"), "leaving a loaded child grouped it as Earlier")

local current = session("now", parent)
state.running[current] = { started_at = 200 }
guard.touch()
assert(row("now"), "new spawned child is missing")
state.running[current] = nil
state.awaiting[current] = true
guard.touch()
assert(row("now") and row("Earlier subagents · 2"), "spawned completion was grouped with saved children")

local function check_group(expanded)
  local line, text = row("Earlier subagents · 2")
  assert(
    line
      and (text:find("├─ Earlier subagents", 1, true) == 1 or text:find("└─ Earlier subagents", 1, true) == 1),
    "Earlier heading lacks its tree branch"
  )
  assert(not text:find("▾", 1, true) and not text:find("▸", 1, true), "Earlier heading has a disclosure icon")
  assert(not vim.wo[win].foldenable and vim.fn.foldclosed(line) == -1, "Earlier used native folds")
  local marks = vim.api.nvim_buf_get_extmarks(
    board,
    vim.api.nvim_create_namespace("yap.guard.hl"),
    { line - 1, 0 },
    { line - 1, -1 },
    { details = true }
  )
  local muted = false
  for _, mark in ipairs(marks) do
    local detail = mark[4]
    assert(not detail.sign_text and not detail.line_hl_group, "Earlier has a sign or line background")
    if detail.hl_group == "YapGuardHistory" then
      muted = true
      assert(mark[3] == 0 and detail.end_col == #text, "muted highlight misses part of Earlier row")
    end
  end
  assert(muted, "Earlier row does not use YapGuardHistory")
  local hl = vim.api.nvim_get_hl(0, { name = "YapGuardHistory", link = false })
  local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
  assert(hl.fg == comment.fg and not hl.bg and not hl.bold and not hl.italic, "Earlier is not plain muted text")
end
check_group(false)
select("Earlier subagents · 2")
local collapsed_lines = vim.api.nvim_buf_line_count(board)
key("<Tab>")
check_group(true)
assert(row("old") and row("selected"), "Tab did not reveal saved children")
for _, label in ipairs({ "old", "selected" }) do
  local line, text = row(label)
  assert(text:match("%d+[smhd].* ago$"), "earlier child lacks last-activity age")
  assert(not text:find("├─", 1, true) and not text:find("└─", 1, true), "archived entry has an extra branch")
  local marks = vim.api.nvim_buf_get_extmarks(
    board,
    vim.api.nvim_create_namespace("yap.guard.hl"),
    { line - 1, 0 },
    { line - 1, -1 },
    { details = true }
  )
  local muted = 0
  for _, mark in ipairs(marks) do
    if mark[4].hl_group == "YapGuardHistory" then
      muted = muted + 1
    end
    assert(
      mark[4].hl_group ~= "YapGuardSection" and mark[4].hl_group ~= "YapGuardGranted",
      "archived entry looks active"
    )
  end
  assert(muted >= 3, "archived rail, icon and title must all be muted")
end

assert(vim.api.nvim_buf_line_count(board) == collapsed_lines + 2, "Earlier expansion did not insert ordinary rows")
for _ = 1, 3 do
  guard.touch()
  check_group(true)
  assert(row("old") and row("selected"), "refresh lost Earlier expansion")
end
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "default" })
check_group(true)
key("za")
check_group(false)
assert(not row("old") and not row("selected"), "za did not collapse Earlier children")
key("za")
check_group(true)
assert(row("old") and row("selected"), "za did not expand Earlier children")
-- History and Earlier are siblings; the rail must continue to history.
guard.record_result(parent, { tool = "bash", command = '{"command":"echo history"}' }, true)
guard.touch()
assert(
  row("Recent approvals · 1") and not row("Allowed  bash echo history"),
  "history must start collapsed with count"
)
select("Recent approvals · 1")
key("<CR>")
local function check_history_rails()
  local _, group = row("Earlier subagents · 2")
  local _, history = row("Recent approvals")
  assert(group:match("^├─"), "Earlier must continue to its history sibling")
  assert(history:match("^└─"), "history must close the sibling rail")
  assert(#group:match("^%s*") == #history:match("^%s*"), "history branch is offset from Earlier")
  local _, entry = row("Allowed  bash echo history")
  assert(#entry:match("^%s*") == #history:match("^%s*") + 5, "decision is not nested under history")
end
check_history_rails()
select("Earlier subagents · 2")
key("<Tab>")
check_history_rails()
key("<Tab>")
check_history_rails()
vim.fn.delete(root, "rf")
print("OK Guard saved-only Earlier grouping, attention, styling and stable selection")
