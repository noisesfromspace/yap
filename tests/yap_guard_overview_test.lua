local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns = 200
vim.o.lines = 60
vim.o.laststatus = 2
vim.o.hidden = true

local a = yap.new({ provider = "mock", model = "m1", hidden = true })
local b = yap.new({ provider = "mock", model = "m1", hidden = true })
local child = yap.new({ provider = "mock", model = "m1", hidden = true, agent = "scout" })
fm.update(a, { description = "overview-alpha" })
fm.update(b, { description = "overview-beta" })
fm.update(child, { description = "a redundant generated child description" })
vim.b[child].yap_subagent_parent = a
vim.b[child].yap_subagent_id = "scout"
state.subagent_children[a] = { scout = child }
state.running[a] = { started_at = vim.uv.now() - 65000 }
state.live[a] = { name = "bash", since = os.time() - 5 }
state.steer[a] = "next instruction"
vim.b[a].yap_usage = { prompt = 876543, completion = 123456, cost = 12.34 }
vim.b[a].yap_session_usage = { prompt = 876543, completion = 123456, cost = 12.34 }

local editing = vim.api.nvim_get_current_win()
guard.toggle(a)
local board = guard.buf(a)
local win = vim.api.nvim_get_current_win()
local function lines()
  return vim.api.nvim_buf_get_lines(board, 0, -1, false)
end
local function row(needle)
  for i, line in ipairs(lines()) do
    if line:find(needle, 1, true) then
      return i, line
    end
  end
end
local function select(needle)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { assert(row(needle), "missing row: " .. needle), 0 })
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function hints()
  return vim.api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win }).str:match("^%s*(.-)%s*$")
end
local function display_col(line, text)
  local byte = assert(line:find(text, 1, true), "missing cell: " .. text .. " in " .. line)
  return vim.fn.strdisplaywidth(line:sub(1, byte - 1))
end

local initial = lines()
assert(
  initial[1]:find(yap.config.icons.running, 1, true) == 1 and initial[1]:find(" overview-alpha", 1, true),
  "first root must start on line one without headings"
)
assert(#initial == 3, "expected exactly three session rows without separators")
local ai, alpha = row("overview-alpha")
local ci, scout = row("scout")
local bi, beta = row("overview-beta")
assert(ai == 1 and ci == 2 and bi == 3, "session rows must be contiguous")
assert(
  scout:find("└─ " .. yap.config.icons.idle .. " scout", 1, true),
  "child must use its short assigned role, not a generated description"
)
assert(not th.lines(board):find("redundant generated", 1, true), "child generated description leaked into overview")
assert(
  display_col(alpha, yap.config.icons.running) == display_col(beta, yap.config.icons.idle),
  "root state column is misaligned"
)
assert(display_col(scout, yap.config.icons.idle) == 3, "child status must follow its column-zero connector")
assert(
  display_col(beta, yap.config.icons.idle) == display_col(alpha, yap.config.icons.running),
  "second root state column is misaligned"
)
assert(alpha:find(yap.config.icons.running, 1, true) == 1, "leading running glyph missing")
assert(beta:find(yap.config.icons.idle, 1, true) == 1, "leading idle glyph missing")
assert(alpha:find("bash; steer pending", 1, true), "combined activity missing")
assert(alpha:match("%d+[smh]$"), "running session lacks elapsed time before project")
-- Leaves cannot expand; a completed reply uses the configured waiting glyph.
select("scout")
local leaf_lines = lines()
key("<Tab>")
assert(vim.deep_equal(lines(), leaf_lines), "Tab changed a leaf session")
assert(vim.api.nvim_win_get_cursor(win)[1] == ci, "leaf Tab moved selection")
state.awaiting[b] = true
guard.touch()
local _, ready = row("overview-beta")
assert(ready:find(yap.config.icons.waiting, 1, true) == 1, "completed reply lacks leading waiting glyph")
assert(not ready:find("Ready", 1, true), "completed reply must not spell out its state")
state.awaiting[b] = nil
guard.touch()
local text = th.lines(board)
for _, forbidden in ipairs({ "$12.34", "876543", "123456", "Context", "Cost", "Tokens", "Running", "Idle" }) do
  assert(not text:find(forbidden, 1, true), "overview exposes cost/context usage: " .. forbidden)
end
local _, count = text:gsub("steer pending", "")
assert(count == 1, "activity is duplicated outside the session row")

-- The footer is deliberately small; the rest of the mappings live behind ?.
select("overview-alpha")
assert(hints():match("^Enter open · t output%s+%? help$"), "loaded root lacks output action: " .. hints())
require("harness.client.audit").tool_start(child, "echo overview output")
guard.touch()
select("scout")
assert(hints():match("^Enter open · t output%s+%? help$"), "output footer is not contextual: " .. hints())

-- Narrow layouts remove elapsed time and restore it when widened.
vim.o.columns = 70
guard.touch()
local narrow = lines()
assert(not narrow[1]:find("TIME", 1, true), "narrow overview keeps TIME heading")
local _, narrow_alpha = row("overview-alpha")
assert(not narrow_alpha:match("%d+[smh]%s*$"), "narrow overview keeps elapsed time")
vim.o.columns = 200
guard.touch()
assert(lines()[1]:match("%d+[smh]$"), "widening did not restore elapsed time")

-- Pending rows combine the target and compact reason; full reasons expand on demand.
state.pending_approvals[b] = {
  id = "approval-id-not-a-label",
  tool = "write",
  command = vim.json.encode({ path = "/var/lib/overview-target" }),
  reason = "write target outside allowed write paths (pre-run)",
  ts = os.date("%Y-%m-%dT%H:%M:%S", os.time() - 3600),
}
guard.touch(b)
local pending, pending_text = row("/var/lib/overview-target")
assert(
  pending == row("overview-beta") and pending_text:match("write /var/lib/overview%-target · outside allowed paths$"),
  "approval does not lead with its target"
)
assert(not row("write target outside allowed write paths (pre-run)"), "full reason must start collapsed")
assert(
  not pending_text:find("approval-id", 1, true) and pending_text:match("%[.-%]"),
  "pending approval has an ID chip"
)
assert(not pending_text:find("ago", 1, true) and not pending_text:find("1h", 1, true), "pending approval shows age")
select("/var/lib/overview-target")
assert(
  hints():match("^r approve · d deny · Enter open%s+%? help$"),
  "pending footer includes unrelated actions: " .. hints()
)
local failures = {}
local function regression(name, check)
  local ok, err = pcall(check)
  if not ok then
    failures[#failures + 1] = name .. ": " .. tostring(err)
  end
end
regression("approval reason", function()
  local reason = "write target outside allowed write paths (pre-run)"
  local before = vim.api.nvim_buf_line_count(board)
  local cursor = vim.api.nvim_win_get_cursor(win)
  key("<Tab>")
  assert(row(reason) == pending + 2, "Tab did not reveal the exact full reason")
  assert(row("/var/lib/overview-target") == pending, "Tab hid or moved command target")
  assert(vim.api.nvim_buf_line_count(board) == before + 2, "expansion should show target and full reason")
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor), "reason expansion moved selection")
  guard.touch()
  assert(row(reason) == pending + 2, "refresh forgot expanded reason")
  key("za")
  assert(not row(reason), "za did not collapse full reason")
  assert(lines()[pending] == pending_text, "collapse changed compact approval row")
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor), "reason collapse moved selection")
  guard.touch()
  assert(not row(reason), "refresh forgot collapsed reason")
end)

regression("Enter inspection", function()
  -- Enter inspects, including from a collapsed root, and never expands the tree.
  select("overview-alpha")
  key("<Tab>")
  assert(not row("scout"), "root collapse left child visible")
  local collapsed_count = vim.api.nvim_buf_line_count(board)
  local enter = vim.fn.maparg("<CR>", "n", false, true)
  assert(enter.buffer == 1, "Guard lacks an Enter mapping")
  key("<CR>")
  assert(
    vim.api.nvim_get_current_win() == editing and vim.api.nvim_get_current_buf() == a,
    "Enter did not open transcript in last editing window"
  )
  assert(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == board, "Enter replaced or closed Guard")
  assert(vim.api.nvim_buf_line_count(board) == collapsed_count and not row("scout"), "Enter expanded the tree")
  vim.api.nvim_set_current_win(win)
  key("za")
  assert(row("scout"), "za did not restore child after inspection")
end)

regression("help documentation", function()
  select("overview-alpha")
  local help_root = vim.fn.tempname()
  vim.fn.mkdir(help_root .. "/doc", "p")
  vim.fn.writefile(vim.fn.readfile(th.ROOT .. "/doc/yap.txt"), help_root .. "/doc/yap.txt")
  vim.cmd("helptags " .. vim.fn.fnameescape(help_root .. "/doc"))
  vim.opt.runtimepath:prepend(help_root)
  key("?")
  assert(vim.bo.buftype == "help", "? did not open documentation")
  assert(vim.api.nvim_get_current_line():find("yap%-board%-shortcuts"), "wrong help section")
  local help = th.lines(vim.api.nvim_get_current_buf())
  for _, shortcut in ipairs({ "<CR>", "<Tab> / za", "r / d", "Ctrl-W v", "Ctrl-W s", "<leader>s" }) do
    assert(help:find(shortcut, 1, true), "docs missing " .. shortcut)
  end
  assert(vim.api.nvim_win_get_buf(win) == board, "help replaced Guard")
  vim.cmd.close()
  vim.api.nvim_set_current_win(win)
end)

state.running[a] = nil
state.pending_approvals[b] = nil
assert(#failures == 0, table.concat(failures, "\n"))
print("OK Guard overview")
