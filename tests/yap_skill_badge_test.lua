local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
-- skills_dir lives under the real home so the `~`-prefixed read path case can
-- be exercised against the same directory in any environment.
local skills_dir = vim.fn.expand("~") .. "/skills"
yap.setup({
  model_groups = th.MOCK,
  skills_dir = skills_dir,
})
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local function header(id, args)
  return ('<!-- yap:tool {"id":"%s","name":"read","arguments":%s} -->'):format(id, args)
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

-- A plain skill read badges with the book glyph, muted like the other
-- informational badges.
local skill = sign_for(header("s", '{"file_path":"' .. skills_dir .. '/cal.md"}'))
assert(skill and skill.text == "󱓷" and skill.hl == "YapBadgeComment", vim.inspect(skill))

-- The deprecated `path` alias resolves the same way.
local alias = sign_for(header("a", '{"path":"' .. skills_dir .. '/writing.md"}'))
assert(alias and alias.text == "󱓷", vim.inspect(alias))

-- `~`-prefixed paths and a trailing :START-END line range still match, since
-- the read tool accepts both.
local ranged = sign_for(header("r", '{"file_path":"~/skills/cal.md:1-20"}'))
assert(ranged and ranged.text == "󱓷", vim.inspect(ranged))

-- A read outside skills_dir is an ordinary file read: no badge.
local ordinary = sign_for(header("o", '{"file_path":"/etc/nixos/flake.nix"}'))
assert(ordinary == nil, vim.inspect(ordinary))

-- A non-read tool under skills_dir is not a skill load.
local not_read = sign_for('<!-- yap:tool {"id":"b","name":"bash","arguments":{"command":"ls /skills"}} -->')
assert(not_read == nil, vim.inspect(not_read))

-- An abnormal outcome outranks the skill marker: a skill read that errored
-- shows the error glyph, not the book.
local errored = sign_for(
  header("e", '{"file_path":"' .. skills_dir .. '/cal.md"}'),
  { '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->' }
)
assert(errored and errored.text == "" and errored.hl == "YapBadgeError", vim.inspect(errored))

print("OK skill badge")
