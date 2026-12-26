local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
yap.setup({ model_groups = th.MOCK })
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local CLOSE_GLYPH = "󰍃" -- nf-md-logout
local CLOSE_PLAIN = "⏻"

local function header(id, name)
  return ('<!-- yap:tool {"id":"%s","name":"%s","arguments":{}} -->'):format(id, name)
end

-- Build a one-tool-region buffer and return its badge. `trailer` lines sit
-- inside the region, before the closer (a tool_outcome event), mirroring a
-- real transcript.
local function sign_for(header_line, trailer)
  local lines = {
    header_line,
    "result",
  }
  if trailer then
    vim.list_extend(lines, trailer)
  end
  vim.list_extend(lines, { "<!-- /yap:tool -->", "" })
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local p = structure.parse(buf)
  local r = p.regions[1]
  assert(r and r.kind == "tool", "expected a tool region, got " .. vim.inspect(p.regions))
  return badge.sign(buf, r.start, r.finish or vim.api.nvim_buf_line_count(buf))
end

-- A close_session call badges with the logout mark, muted like the other
-- informational badges.
local call = sign_for(header("c", "close_session"))
assert(call and call.text == CLOSE_GLYPH and call.hl == "YapBadgeComment", vim.inspect(call))

-- Other native tools do not draw the close mark.
for _, name in ipairs({ "bash", "read", "subagent", "mcp_github_x" }) do
  local other = sign_for(header("n", name))
  assert(other == nil or other.text ~= CLOSE_GLYPH, name .. " must not badge as close_session: " .. vim.inspect(other))
end

-- An abnormal outcome outranks the close mark: a close_session that errored
-- shows the error glyph, not the logout mark.
local errored = sign_for(
  header("e", "close_session"),
  { '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->' }
)
assert(errored and errored.text == "" and errored.hl == "YapBadgeError", vim.inspect(errored))

-- nerd_font = false swaps the mark for its plain fallback.
yap.config.nerd_font = false
local plain = sign_for(header("p", "close_session"))
assert(plain and plain.text == CLOSE_PLAIN, vim.inspect(plain))
yap.config.nerd_font = true

print("OK close_session badge")
