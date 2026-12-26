local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
th.load()
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local nerd = require("harness").config.nerd_font
assert(nerd == true, "test assumes the nerd-font default")

-- Build a one-tool-region buffer: the tool_program event sits inside the
-- region (between the result and the closer, as the backend emits it), and
-- optional trailer lines (guard decision, outcome) also precede the closer.
local function bash_sign(command, progs, priv, trailer)
  local lines = {
    ('<!-- yap:tool {"id":"b","name":"bash","arguments":{"command":"%s"}} -->'):format(command),
    "result",
    ('<!-- yap:event {"type":"tool_program","name":"bash","progs":%s,"priv":%s} -->'):format(
      vim.json.encode(progs),
      tostring(priv)
    ),
  }
  if trailer then
    vim.list_extend(lines, trailer)
  end
  lines[#lines + 1] = "<!-- /yap:tool -->"
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local p = structure.parse(buf)
  return buf, p
end

local function sign(buf, p)
  local r = p.regions[1]
  return badge.sign(buf, r.start, r.finish or vim.api.nvim_buf_line_count(buf))
end

-- The parser keys the tool_program event to its tool and keeps the payload.
local buf, p = bash_sign("git status", { "git" }, false)
assert(#p.tool_programs == 1, "tool_programs: " .. #p.tool_programs)
local tp = p.tool_programs[1]
assert(tp.tool_start == 1 and tp.progs[1] == "git" and tp.priv == false, vim.inspect(tp))

-- An allowlisted program shows its glyph, muted like the other informational
-- badges.
local git = sign(buf, p)
assert(git and git.text == "󰊢" and git.hl == "YapBadgeComment", vim.inspect(git))

-- A command with no allowlisted program falls back to the generic terminal.
buf, p = bash_sign("echo hi", { "echo" }, false)
local generic = sign(buf, p)
assert(generic and generic.text == "󰆍" and generic.hl == "YapBadgeComment", vim.inspect(generic))

-- A `cd` prefix resolves to the first allowlisted command, not `cd`.
buf, p = bash_sign("cd /tmp && git log", { "cd", "git" }, false)
assert(sign(buf, p).text == "󰊢", "multi-command must prefer the allowlisted program")

-- A privileged (sudo) command badges the escalation above the plain approval
-- check: the crown is the more informative fact.
buf, p = bash_sign("sudo make", { "make" }, true, { '<!-- yap:event {"type":"guard_decision","outcome":"approved"} -->', "" })
local sudo = sign(buf, p)
assert(sudo and sudo.text == "" and sudo.hl == "YapBadgeWarn", vim.inspect(sudo))

-- A denied sudo shows the denial, not the crown: the command never ran.
buf, p = bash_sign("sudo make", { "make" }, true, { '<!-- yap:event {"type":"guard_decision","outcome":"denied"} -->', "" })
assert(sign(buf, p).text == "", "denied sudo must show the denial glyph")

-- An abnormal outcome outranks the program icon: a failed git shows the error.
buf, p = bash_sign("git status", { "git" }, false, { '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->', "" })
assert(sign(buf, p).text == "", "errored program must show the error glyph")

-- A gated but unprivileged command shows the approval check, not the program.
buf, p = bash_sign("git push", { "git" }, false, { '<!-- yap:event {"type":"guard_decision","outcome":"approved"} -->', "" })
assert(sign(buf, p).text == "", "approved program must show the approval check")

-- A :YapClear replaces only the result body: the trailing tool_program event
-- is display-only, so a cleared bash fold keeps its program icon instead of
-- wiping it with the result.
local clear_buf = bash_sign("git status", { "git" }, false)
local clear_regions = structure.tool_regions(clear_buf)
assert(#clear_regions == 1, "one tool region")
assert(
  clear_regions[1].body_start == 2 and clear_regions[1].body_finish == 2,
  "clear body must exclude the program event: " .. vim.inspect(clear_regions[1])
)

-- A subagent delegation badges the robot glyph.
local sub_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(sub_buf)
vim.api.nvim_buf_set_lines(sub_buf, 0, -1, false, {
  '<!-- yap:tool {"id":"s","name":"subagent","arguments":{"agent":"audit","task":"x"}} -->',
  "child answer",
  "<!-- /yap:tool -->",
})
local sp = structure.parse(sub_buf)
local sub = sign(sub_buf, sp)
assert(sub and sub.text == "󱙺" and sub.hl == "YapBadgeComment", vim.inspect(sub))

-- The plain-unicode branch swaps every program glyph for its two-letter (or
-- prompt) fallback.
require("harness").config.nerd_font = false
buf, p = bash_sign("git status", { "git" }, false)
assert(sign(buf, p).text == "gi", "plain git: " .. vim.inspect(sign(buf, p)))
buf, p = bash_sign("echo hi", { "echo" }, false)
assert(sign(buf, p).text == "$", "plain generic: " .. vim.inspect(sign(buf, p)))
buf, p = bash_sign("sudo make", { "make" }, true)
assert(sign(buf, p).text == "#", "plain sudo: " .. vim.inspect(sign(buf, p)))
assert(sign(sub_buf, sp).text == "@", "plain subagent: " .. vim.inspect(sign(sub_buf, sp)))

print("OK program badge")
