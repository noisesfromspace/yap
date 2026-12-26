local M = {}

local frontmatter = require("harness.model.frontmatter")
local paths = require("harness.path")
local session = require("harness.session")

--- Parent session id, or nil for an ordinary conversation (including standalone roles).
function M.caller(buf)
  local e = frontmatter.end_line(buf)
  local fm = e and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false)) or nil
  local parent = vim.b[buf].yap_subagent_parent
  if parent and vim.api.nvim_buf_is_valid(parent) and vim.b[parent].yap then
    return paths.session_name(session.display_path(parent))
  end
  if fm and fm.subagent_parent and fm.subagent_parent ~= "" then
    return vim.fn.fnamemodify(paths.expand_home(fm.subagent_parent), ":t")
  end
end

return M
