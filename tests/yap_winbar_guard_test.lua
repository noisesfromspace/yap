local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local state = require("harness.state")
local spinner = require("harness.ui.spinner")
yap.setup({ bin = th.BIN, model_groups = th.MOCK })
local buf = yap.new({ provider = "mock", model = "m1" })
local icons = yap.config.icons
local function left()
  return assert(yap.winbar(buf):match("^(.-)%%="))
end
local function drawn()
  return vim.api.nvim_eval_statusline(left(), { winid = 0, use_winbar = true, maxwidth = 200 }).str
end
local function check(status, group)
  local bar = left()
  assert(bar:find("%#YapAuto#auto-approval", 1, true), "auto-approval label missing: " .. bar)
  assert(drawn():find(icons.cap_r .. " · auto-approval ", 1, true), "separator spacing wrong: " .. drawn())
  assert(bar:find("%#YapIslandCap#" .. icons.cap_l, 1, true), "normal cap missing")
  assert(bar:find("%#Yap" .. group .. "#" .. status, 1, true), "status changed: " .. bar)
  assert(not bar:find("GuardCap", 1, true), "old cap styling remains")
end
assert(not left():find("auto-approval", 1, true), "label shown while disabled")
state.auto_accept[buf] = true
check(icons.idle, "Idle")
assert(vim.api.nvim_get_hl(0, { name = "YapAuto", link = false }).bold, "label is not bold")

state.running[buf] = {}
spinner.begin(buf)
check(spinner.glyph(buf), "BusySpin")
state.pending_approvals[buf] = { id = "parked" }
check(icons.approval, "Approval")
state.pending_approvals[buf] = nil
state.running[buf] = nil
spinner.cancel(buf)
state.errors[buf] = "failed"
check(icons.error, "Error")
state.errors[buf] = nil

-- The text label needs no patched font.
yap.config.nerd_font = false
icons.cap_l, icons.cap_r = "[", "]"
check(icons.idle, "Idle")
state.auto_accept[buf] = nil
assert(not left():find("auto-approval", 1, true), "label remained after disabling")
state.auto_accept[buf] = true
vim.cmd("vsplit")
local other = vim.api.nvim_get_current_win()
local original = vim.fn.win_getid(vim.fn.winnr("#"))
vim.g.statusline_winid = original
assert(not yap.winbar(buf):find("auto-approval", 1, true), "inactive window shows auto-approval")
vim.g.statusline_winid = nil
vim.api.nvim_win_close(other, true)
vim.cmd("vsplit")
vim.api.nvim_win_resize(0, 12, -1)
assert(not left():find("auto-approval", 1, true), "orphan label in narrow window")
vim.cmd("close")
state.auto_accept[buf] = nil
local parent = buf
-- Leave room for the persistent child identity as well as auto-approval.
vim.o.columns = 120
buf = yap.new({ provider = "mock", model = "m1" })
vim.b[buf].yap_subagent_parent = parent
assert(not left():find("auto-approval", 1, true), "child label shown while disabled")
state.auto_accept[parent] = true
check(icons.idle, "Idle")
state.auto_accept[parent] = nil
assert(not left():find("auto-approval", 1, true), "child label remained after parent disabled")
state.auto_accept[buf] = true
check(icons.idle, "Idle")
state.auto_accept[buf] = nil
print("OK winbar_guard")
