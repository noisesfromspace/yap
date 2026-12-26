local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local frontmatter = require("harness.model.frontmatter")
local badge = require("harness.ui.badge")
local ns = vim.api.nvim_create_namespace("yap.subagent.reply")
local parent = yap.new({ provider = "mock", model = "m1" })
frontmatter.update(parent, { description = "The caller" })
local parent_id = require("harness.path").session_name(vim.b[parent].yap_path)
local child_path =
  require("harness.client.subagent_names").new_path(vim.fn.fnamemodify(vim.b[parent].yap_path, ":h:h"), parent_id)
local child = yap.new({ path = child_path, provider = "mock", model = "m1", agent = "reviewer" })
local child_id = require("harness.path").session_name(child_path):match("%-([a-z]+%d*)$")
local function marks()
  badge.sync(child)
  return vim.api.nvim_buf_get_extmarks(child, ns, 0, -1, { details = true })
end
assert(not yap.winbar(child):find("SUBAGENT", 1, true), "standalone role is not a child")
assert(#marks() == 0)
frontmatter.update(child, { subagent_parent = "/sessions/26-12/25-003" })
vim.b[child].yap_subagent_parent = parent
vim.api.nvim_buf_set_lines(child, -1, -1, false, { "# @assistant", "Done.", "# @user", "", "Follow up" })
local before = th.lines(child)
vim.o.columns = 160
local wb = yap.winbar(child)
assert(wb:find("SUBAGENT", 1, true), wb)
assert(not wb:find("caller:", 1, true), wb)
assert(not wb:find("The caller", 1, true), wb)
assert(wb:find("%#YapIslandSubagent#" .. child_id .. "%*", 1, true), wb)
assert(not wb:find(parent_id, 1, true), wb)
local _, child_count = wb:gsub(vim.pesc(child_id), "")
assert(child_count == 1, "child handle must appear once: " .. wb)
local parent_hl = vim.api.nvim_get_hl(0, { name = "YapIslandSubagent", link = false })
assert(parent_hl.bold, "parent id is not bold")
assert(parent_hl.bg == vim.api.nvim_get_hl(0, { name = "YapIsland", link = false }).bg)
assert(#marks() == 0, "subagent reply reminder should not be displayed")
assert(th.lines(child) == before, "badge sync changed the transcript")

-- The type label survives the width ladder and an inactive split.
vim.cmd("vsplit")
local win = vim.api.nvim_get_current_win()
vim.api.nvim_win_resize(win, 24, -1)
vim.g.statusline_winid = win
assert(yap.winbar(child):find("SUBAGENT", 1, true))
vim.cmd("wincmd p")
assert(yap.winbar(child):find("SUBAGENT", 1, true))
vim.g.statusline_winid = nil
vim.api.nvim_win_close(win, true)

-- Reopened children retain the cue even without a loaded caller.
vim.b[child].yap_subagent_parent = nil
assert(yap.winbar(child):find("SUBAGENT", 1, true))
assert(yap.winbar(child):find("%#YapIslandSubagent#" .. child_id .. "%*", 1, true))
assert(#marks() == 0, "reopened child should not display a reply reminder")
vim.api.nvim_buf_set_lines(child, -1, -1, false, { "# @assistant", "Next answer", "```", "# @user", "```" })
assert(#marks() == 0, "fenced heading became a reply target")
local e = frontmatter.end_line(child)
local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(child, 0, e, false))
fm.subagent_parent = nil
frontmatter.write(child, e, fm)
assert(not yap.winbar(child):find("SUBAGENT", 1, true))
assert(#marks() == 0)
print("subagent identity OK")
