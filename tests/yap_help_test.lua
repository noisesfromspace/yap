local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local buf = yap.new()
local session_win = vim.api.nvim_get_current_win()

local help_root = vim.fn.tempname()
vim.fn.mkdir(help_root .. "/doc", "p")
vim.fn.writefile(vim.fn.readfile(th.ROOT .. "/doc/yap.txt"), help_root .. "/doc/yap.txt")
vim.cmd("helptags " .. vim.fn.fnameescape(help_root .. "/doc"))
vim.opt.runtimepath:prepend(help_root)

local function check_help(key, tag)
  local win = vim.api.nvim_get_current_win()
  local source = vim.api.nvim_get_current_buf()
  local mapping = vim.fn.maparg(key, "n", false, true)
  assert(type(mapping.callback) == "function", key .. " help shortcut missing")
  mapping.callback()
  assert(vim.bo.buftype == "help", key .. " did not open Vim help")
  assert(vim.api.nvim_get_current_line():find("*" .. tag .. "*", 1, true), "wrong help section")
  assert(vim.api.nvim_win_get_config(0).relative == "", "help opened as a float")
  assert(vim.api.nvim_win_get_buf(win) == source, "help replaced its source panel")
  vim.cmd.close()
  vim.api.nvim_set_current_win(win)
end

check_help("g?", "yap-keymaps")
yap.scratch_toggle()
check_help("g?", "yap-scratch")
vim.api.nvim_set_current_win(session_win)
yap.live(buf)
check_help("g?", "yap-live")
require("harness.ui.guard").toggle()
check_help("g?", "yap-board-shortcuts")
check_help("?", "yap-board-shortcuts")

-- A remapped help key is shared by all panels; an empty key disables it.
for _, key in ipairs({ "gh", "" }) do
  vim.api.nvim_set_current_win(session_win)
  vim.cmd("only")
  yap.setup({ keymaps = { help = key } })
  local session = yap.new()
  local win = vim.api.nvim_get_current_win()
  local function check_mapping()
    assert(vim.fn.maparg("g?", "n", false, true).buffer ~= 1, "old help key still bound")
    if key ~= "" then
      assert(vim.fn.maparg(key, "n", false, true).buffer == 1, "custom help key missing")
    end
  end
  check_mapping()
  yap.scratch_toggle()
  check_mapping()
  vim.api.nvim_set_current_win(win)
  yap.live(session)
  check_mapping()
end
print("OK help pages")
