local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local fold = require("harness.ui.fold")
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local function heading(scan, role)
  for _, h in ipairs(scan.headings) do
    if h.role == role then
      return h.line
    end
  end
  return nil
end

-- A reply that cost more than the guard allowed and then was stopped.
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "---",
  "description: no fork",
  "---",
  "",
  "# @system",
  "",
  "helpful",
  "",
  "# @user",
  "",
  "go",
  "",
  '<!-- yap:event {"type":"cost_override","combo":"mock/m1","estimate_usd":1.25,"ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @assistant",
  "",
  "reply",
  "",
  '<!-- yap:event {"type":"turn_stopped","outcome":"stopped","ts":"2025-09-29T19:22:33Z"} -->',
  "",
})

local p = structure.parse(buf)
local assistant = assert(heading(p, "assistant"), "no assistant heading")
local finish = vim.api.nvim_buf_line_count(buf)

assert(#p.events == 2, "events: " .. #p.events)
local cost, stop = p.events[1], p.events[2]
assert(cost.kind == "cost_override" and cost.assistant == assistant, "cost: " .. vim.inspect(cost))
assert(
  stop.kind == "turn_stopped" and stop.outcome == "stopped" and stop.assistant == assistant,
  "stop: " .. vim.inspect(stop)
)

-- A cost override or stop marker is historical content, not a summary on the
-- `# @assistant` line: message headings carry no badge.
local sgn = badge.sign(buf, assistant, finish)
assert(sgn == nil, "assistant heading must not badge: " .. vim.inspect(sgn))

-- No fork marker here: the frontmatter fold stays a plain string.
assert(fold.text(1, 3) == "▸ options", "frontmatter badge without fork: " .. vim.inspect(fold.text(1, 3)))

-- A fork is a session-level fact and badges the frontmatter fold's sign
-- column.
local fork_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(fork_buf)
vim.api.nvim_buf_set_lines(fork_buf, 0, -1, false, {
  "---",
  "description: fork",
  "---",
  "",
  "# @system",
  "",
  "helpful",
  "",
  "# @user",
  "",
  "go",
  "",
  '<!-- yap:event {"type":"session_forked","source":"file:///src","ts":"2025-09-29T19:22:33Z"} -->',
  "",
})
local fork_sign = badge.sign(fork_buf, 1, 3)
assert(fork_sign and fork_sign.text == "" and fork_sign.hl == "YapBadgeComment", vim.inspect(fork_sign))

-- A reopened session's resume marker also leaves the heading unbadged.
local resume_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(resume_buf)
vim.api.nvim_buf_set_lines(resume_buf, 0, -1, false, {
  "# @user",
  "",
  "continue",
  "",
  '<!-- yap:event {"type":"session_resumed","text":"Session resumed","ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @assistant",
  "",
  "answer",
  "",
})
local resume_sign =
  badge.sign(resume_buf, heading(structure.parse(resume_buf), "assistant"), vim.api.nvim_buf_line_count(resume_buf))
assert(resume_sign == nil, "resumed assistant heading must not badge: " .. vim.inspect(resume_sign))

-- The user-gap notes fold as their own regions and badge the gutter with a
-- per-event muted glyph (broom for cleared output, stop for a cancelled
-- turn, fork for a fork record). Open in view 3, labelled with their text.
local note_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(note_buf)
vim.api.nvim_buf_set_lines(note_buf, 0, -1, false, {
  "# @user",
  "",
  "question",
  "",
  '<!-- yap:event {"type":"tool_output_cleared","text":"Cleared 3 tool results","count":3,"ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @assistant",
  "",
  "answer",
  "",
  '<!-- yap:event {"type":"turn_stopped","text":"Turn cancelled","outcome":"discarded","ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @user",
  "",
  "next",
  "",
  '<!-- yap:event {"type":"session_forked","text":"Session forked","source":"file:///src","ts":"2025-09-29T19:22:33Z"} -->',
  "",
})
fold.setup_buffer(note_buf)
local function note_line(typ)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(note_buf, 0, -1, false)) do
    if line:find('"type":"' .. typ .. '"', 1, true) then
      return i
    end
  end
  return nil
end
local cleared_line = assert(note_line("tool_output_cleared"), "cleared marker")
local stopped_line = assert(note_line("turn_stopped"), "stopped marker")
local forked_line = assert(note_line("session_forked"), "forked marker")

local kinds = {}
for _, u in ipairs(structure.units(structure.parse(note_buf))) do
  kinds[u.kind] = (kinds[u.kind] or 0) + 1
end
assert(kinds["region:tool_output_cleared"] == 1, "cleared note not a region")
assert(kinds["region:turn_stopped"] == 1, "stopped note not a region")
assert(kinds["region:session_forked"] == 1, "forked note not a region")

for _, line in ipairs({ cleared_line, stopped_line, forked_line }) do
  assert(vim.fn.foldclosed(line) == line, "note not folded at view 2: " .. line)
end
assert(vim.fn.foldtextresult(cleared_line):find("Cleared 3 tool results", 1, true), "cleared label")
assert(vim.fn.foldtextresult(stopped_line):find("Turn cancelled", 1, true), "stopped label")
assert(vim.fn.foldtextresult(forked_line):find("Session forked", 1, true), "forked label")
fold.set_view_level(3)
for _, line in ipairs({ cleared_line, stopped_line, forked_line }) do
  assert(vim.fn.foldclosed(line) == -1, "note folded at view 3: " .. line)
end
fold.set_view_level(2)

local cleared_sgn = badge.sign(note_buf, cleared_line, cleared_line)
assert(cleared_sgn and cleared_sgn.text == "󰃢" and cleared_sgn.hl == "YapBadgeComment", vim.inspect(cleared_sgn))
local stopped_sgn = badge.sign(note_buf, stopped_line, stopped_line)
assert(stopped_sgn and stopped_sgn.text == "" and stopped_sgn.hl == "YapBadgeComment", vim.inspect(stopped_sgn))
local forked_sgn = badge.sign(note_buf, forked_line, forked_line)
assert(forked_sgn and forked_sgn.text == "" and forked_sgn.hl == "YapBadgeComment", vim.inspect(forked_sgn))

-- A finished-turn reading is the last top-level note: it folds as its own
-- region, labels its fold with the turn's cost, and badges the gutter with a
-- muted gauge (percent in plain mode).
local reading_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(reading_buf)
vim.api.nvim_buf_set_lines(reading_buf, 0, -1, false, {
  "# @user",
  "",
  "go",
  "",
  "# @assistant",
  "",
  "answer",
  "",
  '<!-- yap:event {"type":"turn_reading","context_window":1000000,"context_prompt":420000,"model":"mock/m1","cost":0.5,"ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @user",
  "",
})
fold.setup_buffer(reading_buf)
local reading_line = 9
local reading_kinds = {}
for _, u in ipairs(structure.units(structure.parse(reading_buf))) do
  reading_kinds[u.kind] = (reading_kinds[u.kind] or 0) + 1
end
assert(reading_kinds["region:turn_reading"] == 1, "reading note not a region")
assert(vim.fn.foldclosed(reading_line) == reading_line, "reading not folded at view 2")
local rtext = fold.text(reading_line, reading_line)
local rlabel = type(rtext) == "string" and rtext
  or table.concat(vim.tbl_map(function(c) return c[1] end, rtext), "")
assert(rlabel:find("$0.5", 1, true), "reading label: " .. rlabel)
fold.set_view_level(3)
assert(vim.fn.foldclosed(reading_line) == -1, "reading folded at view 3")
fold.set_view_level(2)
local reading_sgn = badge.sign(reading_buf, reading_line, reading_line)
assert(reading_sgn and reading_sgn.text == "󰊚" and reading_sgn.hl == "YapBadgeComment", vim.inspect(reading_sgn))

print("OK event badges")
