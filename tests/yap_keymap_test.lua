vim.g.mapleader = ","
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK, keymaps = { stop = "<M-Esc>", send = "" } })
local buf = yap.new()

local function get_lhs(mode, desc)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
    if m.desc == desc then
      return m.lhs
    end
  end
  return nil
end

assert(get_lhs("n", "yap: stop in-flight request") == "<M-Esc>", "custom stop keymap not applied")
assert(get_lhs("n", "yap: send") == nil, "empty send keymap should disable the normal-mode binding")
assert(get_lhs("i", "yap: send") == nil, "empty send keymap should disable the insert-mode binding")
assert(get_lhs("n", "yap: change model") ~= nil, "unspecified keymap default was not kept")
assert(get_lhs("n", "yap: insert template") == "<C-CR>", "insert keymap is not <C-Enter> in normal mode")
assert(get_lhs("i", "yap: insert template") == "<C-CR>", "insert keymap is missing in insert mode")
local function get_global_lhs(desc)
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if m.desc == desc then
      return m.lhs
    end
  end
  return nil
end
assert(get_global_lhs("yap: sessions") == ",y", "sessions keymap not installed globally")
assert(get_global_lhs("yap: sessions (all projects)") == ",Y", "sessions_all keymap not installed globally")
assert(get_lhs("n", "yap: toggle scratch") == ",s", "scratch default is not <leader>s")
assert(get_lhs("n", "yap: messages (newest first)") == ",p", "message picker default is not <leader>p")
assert(get_global_lhs("yap: Board") == ",b", "Board default is not <leader>b")
assert(vim.fn.maparg(",j", "n") == "", "old scratch default still bound")
assert(vim.fn.maparg(",g", "n") == "", "old Board default still bound")
assert(vim.fn.maparg("+", "n") == "", "native + motion should not be mapped")
assert(vim.fn.maparg("g+", "n") == "", "old all-projects default still bound")
print("OK keymap")
