local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local fold = require("harness.ui.fold")
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"e","name":"edit","arguments":{"path":"f","edits":[]}} -->',
  "Successfully replaced 1 edit(s) in f.",
  "<!-- yap:ui -->",
  "```diff",
  "--- a/f",
  "+++ b/f",
  "@@ -1,2 +1,3 @@",
  "-old1",
  "-old2",
  "+new1",
  "+new2",
  "+new3",
  "```",
  "<!-- /yap:ui -->",
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"b","name":"bash","arguments":{"command":"x"}} -->',
  "```",
  "out",
  "[exit code 7]",
  "```",
  '<!-- yap:event {"type":"tool_outcome","outcome":"exit","code":7} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"r","name":"read","arguments":{"path":"/f"}} -->',
  "```",
  "content",
  "```",
  '<!-- yap:event {"type":"tool_outcome","outcome":"timeout"} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"x","name":"broken","arguments":{"command":"y"}} -->',
  "error: boom",
  '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->',
  "<!-- /yap:tool -->",
  "",
})

local function region_by_name(p, name)
  for _, r in ipairs(p.regions) do
    if r.kind == "tool" then
      local line = vim.api.nvim_buf_get_lines(buf, r.start - 1, r.start, false)[1] or ""
      if line:match('"name":%s*"([^"]+)"') == name then
        return r
      end
    end
  end
  return nil
end

local p = structure.parse(buf)

-- The three outcome markers parsed, keyed by their owning tool's start line.
assert(#p.tool_outcomes == 3, "outcomes: " .. #p.tool_outcomes)
local by_outcome = {}
for _, d in ipairs(p.tool_outcomes) do
  by_outcome[d.outcome] = d
end
assert(by_outcome.exit and by_outcome.exit.code == 7, vim.inspect(by_outcome.exit))
assert(by_outcome.timeout, "timeout outcome missing")
assert(by_outcome.error, "error outcome missing")

-- A nonzero exit badges its fold's sign column as a warning, and the marker
-- folds into the tool region.
local bash = region_by_name(p, "bash")
assert(bash and bash.finish >= by_outcome.exit.line, "exit marker not folded into bash tool")
local bash_sign = badge.sign(buf, bash.start, bash.finish)
assert(bash_sign and bash_sign.text == "󰀨" and bash_sign.hl == "YapBadgeWarn", vim.inspect(bash_sign))

-- A timeout is an error-severity badge.
local read = region_by_name(p, "read")
local read_sign = badge.sign(buf, read.start, read.finish)
assert(read_sign and read_sign.text == "󰗎" and read_sign.hl == "YapBadgeError", vim.inspect(read_sign))

-- A tool error is an error-severity badge.
local errored = region_by_name(p, "broken")
assert(errored, "broken region missing")
local error_sign = badge.sign(buf, errored.start, errored.finish)
assert(error_sign and error_sign.text == "" and error_sign.hl == "YapBadgeError", vim.inspect(error_sign))

-- An edit's display diff counts added/removed lines as colored chunks
-- (DiffAdd for additions, DiffDelete for removals).
local edit = region_by_name(p, "edit")
local edit_chunks = fold.text(edit.start, edit.finish)
assert(type(edit_chunks) == "table", "edit size should be colored chunks, not a badge")
assert(edit_chunks[1][1] == "▸ tool: edit" and edit_chunks[1][2] == "Folded", vim.inspect(edit_chunks))
local plus, slash, minus
for _, c in ipairs(edit_chunks) do
  if c[1] == "+3" then
    plus = c[2]
  elseif c[1] == "/" then
    slash = c[2]
  elseif c[1] == "-2" then
    minus = c[2]
  end
end
assert(plus == "DiffAdd" and minus == "DiffDelete", "edit size colors: " .. vim.inspect(edit_chunks))
assert(slash == "Comment", "diff separator must stay neutral: " .. vim.inspect(edit_chunks))

-- A :YapClear placeholder badges the tool fold's sign column `[Cleared]`
-- (muted: the local output is gone, but the audit log still has it).
local cleared_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(cleared_buf)
vim.api.nvim_buf_set_lines(cleared_buf, 0, -1, false, {
  '<!-- yap:tool {"id":"c","name":"read","arguments":{"path":"/f"}} -->',
  "[output cleared — full output in the audit log: ~/audit:12]",
  "<!-- /yap:tool -->",
  "",
})
local cp = structure.parse(cleared_buf)
assert(cp.regions[1].cleared == true, "cleared flag not parsed")
local cleared_sign = badge.sign(cleared_buf, cp.regions[1].start, cp.regions[1].finish)
assert(cleared_sign and cleared_sign.text == "󰃢" and cleared_sign.hl == "YapBadgeComment", vim.inspect(cleared_sign))

-- The exit-code glyph says what the code *means*, not just "nonzero":
-- 126 not executable, 127 not found, 128+/ -1 killed by signal, else failed.
-- Exit code 1 is the generic failure and shares the plain error symbol, and
-- no exit badge carries a number (the full `[exit code N]` line stays in the
-- tool result body).
local function exit_sign(code, name)
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, {
    '<!-- yap:tool {"id":"x","name":"' .. name .. '","arguments":{"command":"y"}} -->',
    "content",
    '<!-- yap:event {"type":"tool_outcome","outcome":"exit","code":' .. code .. "} -->",
    "<!-- /yap:tool -->",
    "",
  })
  local p = structure.parse(b)
  local s = badge.sign(b, p.regions[1].start, p.regions[1].finish)
  return s and s.text or nil
end
assert(exit_sign(1, "one") == "", "exit 1: " .. tostring(exit_sign(1, "one")))
assert(exit_sign(2, "two") == "󰀨", "exit 2: " .. tostring(exit_sign(2, "two")))
assert(exit_sign(127, "nf") == "", "exit 127: " .. tostring(exit_sign(127, "nf")))
assert(exit_sign(126, "ne") == "", "exit 126: " .. tostring(exit_sign(126, "ne")))
assert(exit_sign(137, "kill") == "󰚌", "exit 137: " .. tostring(exit_sign(137, "kill")))
assert(exit_sign(-1, "sig") == "󰚌", "exit -1: " .. tostring(exit_sign(-1, "sig")))

print("OK tool outcome and edit size")
