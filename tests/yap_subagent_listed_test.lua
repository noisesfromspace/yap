local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local buffers = require("harness.session.buffers")
local parent = yap.new({ provider = "mock", model = "m1", hidden = true })
local child = yap.new({ provider = "mock", model = "m1", hidden = true, agent = "scout" })
vim.b[child].yap_agent = "scout"
vim.b[child].yap_subagent_parent = parent
assert(not vim.bo[child].buflisted, "background child should not enter buffer list")
local win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(win, child)
assert(vim.bo[child].buflisted, "showing child must list it")
local ordinary = vim.api.nvim_create_buf(true, false)
vim.api.nvim_win_set_buf(win, ordinary)
assert(vim.bo[child].buflisted, "hiding opened child must not unlist it")
vim.bo[parent].modified = false
vim.api.nvim_buf_delete(parent, { force = true })
assert(vim.api.nvim_buf_is_loaded(child) and vim.bo[child].buflisted, "orphaned opened child must remain findable")
-- Opening a saved agent must also be listed after adoption.
local path = vim.api.nvim_buf_get_name(child)
vim.bo[child].modified = false
vim.api.nvim_buf_delete(child, { force = true })
local reopened = vim.fn.bufadd(path)
vim.fn.bufload(reopened)
vim.api.nvim_win_set_buf(win, reopened)
buffers.adopt(reopened, path)
assert(vim.bo[reopened].buflisted, "manual adoption must list a displayed child")
print("OK opened subagent buffer listing")
