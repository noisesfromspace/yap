local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
yap.setup({ model_groups = th.MOCK })
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local MCP_GLYPH = "" -- cod-mcp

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

-- An ordinary MCP call badges with the MCP mark, muted like the other
-- informational badges.
local call = sign_for(header("c", "mcp_github_get_latest_release"))
assert(call and call.text == MCP_GLYPH and call.hl == "YapBadgeComment", vim.inspect(call))

-- A lazy server's loader shares the prefix and badges the same way.
local loader = sign_for(header("l", "mcp_playwright"))
assert(loader and loader.text == MCP_GLYPH, vim.inspect(loader))

-- A native tool is not an MCP call, and neither is a name that only starts
-- with the same letters: the underscore is part of the prefix.
for _, name in ipairs({ "bash", "read", "mcpfoo", "not_mcp_x" }) do
  local native = sign_for(header("n", name))
  assert(native == nil, name .. " must not badge: " .. vim.inspect(native))
end

-- An abnormal outcome outranks the MCP mark: a call that errored shows the
-- error glyph, not the mark.
local errored = sign_for(
  header("e", "mcp_censys_get_dns_resolution"),
  { '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->' }
)
assert(errored and errored.text == "" and errored.hl == "YapBadgeError", vim.inspect(errored))

-- nerd_font = false swaps the mark for its plain two-letter fallback.
yap.config.nerd_font = false
local plain = sign_for(header("p", "mcp_exa_web_search_exa"))
assert(plain and plain.text == "mc", vim.inspect(plain))
yap.config.nerd_font = true

print("OK mcp badge")
