local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local structure = require("harness.model.structure")
local badge = require("harness.ui.badge")
local fold = require("harness.ui.fold")

local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"o","name":"bash","arguments":{"command":"x"}} -->',
  "out",
  '<!-- yap:event {"type":"tool_outcome","outcome":"exit","code":7} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"d","name":"bash","arguments":{"command":"y"}} -->',
  "ok",
  '<!-- yap:event {"type":"tool_duration","name":"bash","ms":42000} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"g","name":"bash","arguments":{"command":"z"}} -->',
  "denied",
  '<!-- yap:event {"type":"guard_decision","outcome":"denied"} -->',
  "<!-- /yap:tool -->",
  "",
})

local p = structure.parse(buf)

local function region_by_id(id)
  for _, r in ipairs(p.regions) do
    local line = vim.api.nvim_buf_get_lines(buf, r.start - 1, r.start, false)[1] or ""
    if line:match('"id":%s*"([^"]+)"') == id then
      return r
    end
  end
  return nil
end

local o = assert(region_by_id("o"))
local d = assert(region_by_id("d"))
local g = assert(region_by_id("g"))

-- Inside events key to the open tool's start line, not a trailing closer.
assert(#p.tool_outcomes == 1 and p.tool_outcomes[1].tool_start == o.start, vim.inspect(p.tool_outcomes))
assert(p.tool_outcomes[1].outcome == "exit" and p.tool_outcomes[1].code == 7)
assert(#p.tool_durations == 1 and p.tool_durations[1].tool_start == d.start, vim.inspect(p.tool_durations))
assert(p.tool_durations[1].ms == 42000)
assert(#p.guard_decisions == 1 and p.guard_decisions[1].tool_start == g.start, vim.inspect(p.guard_decisions))
assert(p.guard_decisions[1].outcome == "denied")

-- The region's own closer covers its events.
assert(o.finish == 6, vim.inspect(o))
assert(d.finish == 11, vim.inspect(d))
assert(g.finish == 16, vim.inspect(g))

-- Badges resolve from the inside events.
local os = badge.sign(buf, o.start, o.finish)
assert(os and os.text == "󰀨" and os.hl == "YapBadgeWarn", vim.inspect(os))
local gs = badge.sign(buf, g.start, g.finish)
assert(gs and gs.text == "" and gs.hl == "YapBadgeError", vim.inspect(gs))

-- The duration still renders in the closed tool fold's label.
local function flat(label)
  if type(label) == "string" then
    return label
  end
  local out = {}
  for _, c in ipairs(label) do
    out[#out + 1] = c[1]
  end
  return table.concat(out)
end
assert(flat(fold.text(d.start, d.finish)) == "▸ tool: bash · 42s", vim.inspect(fold.text(d.start, d.finish)))

-- The clear body excludes the inside events: they are display-only, not
-- result text, so :YapClear keeps them.
local regions = structure.tool_regions(buf)
assert(regions[1].body_start == 4 and regions[1].body_finish == 4, vim.inspect(regions[1]))
assert(regions[2].body_start == 9 and regions[2].body_finish == 9, vim.inspect(regions[2]))
assert(regions[3].body_start == 14 and regions[3].body_finish == 14, vim.inspect(regions[3]))

-- A bundled trail behaves like separate markers, including when appended
-- in chunks while streaming. The quoted marker inside the fence is content.
local events = {
  { type = "guard_decision", outcome = "approved" },
  { type = "tool_duration", name = "bash", ms = 42000 },
  { type = "tool_outcome", outcome = "exit", code = 7 },
  { type = "tool_program", progs = { "git" }, priv = true },
}
local marker = "<!-- yap:events " .. vim.json.encode(events) .. " -->"
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @assistant",
  '<!-- yap:tool {"id":"bundle","name":"bash","arguments":{}} -->',
  "```",
  "\\" .. marker,
  "```",
  "<!-- yap:events [",
})
p = structure.parse(buf)
assert(#p.guard_decisions == 0 and #p.tool_outcomes == 0, "quoted or partial bundle parsed")
vim.api.nvim_buf_set_lines(buf, 5, -1, false, { marker, "<!-- /yap:tool -->", "" })
p = structure.extend(buf)
assert(#p.guard_decisions == 1 and p.guard_decisions[1].outcome == "approved")
assert(#p.tool_durations == 1 and p.tool_durations[1].ms == 42000)
assert(#p.tool_outcomes == 1 and p.tool_outcomes[1].code == 7)
assert(#p.tool_programs == 1 and p.tool_programs[1].progs[1] == "git" and p.tool_programs[1].priv)
for _, list in ipairs({ p.guard_decisions, p.tool_durations, p.tool_outcomes, p.tool_programs }) do
  assert(list[1].line == 6 and list[1].tool_start == 2, vim.inspect(list))
end
local bundled_sign = badge.sign(buf, 2, 7)
assert(bundled_sign and bundled_sign.text == "󰀨", vim.inspect(bundled_sign))
assert(flat(fold.text(2, 7)) == "▸ tool: bash · 42s")
regions = structure.tool_regions(buf)
assert(regions[1].body_start == 3 and regions[1].body_finish == 5, vim.inspect(regions[1]))

-- Invalid array members do not hide the valid events that follow them.
vim.api.nvim_buf_set_lines(buf, 5, 6, false, {
  '<!-- yap:events [null,7,{"type":"tool_duration","ms":65000}] -->',
})
p = structure.parse(buf)
assert(#p.tool_durations == 1 and p.tool_durations[1].ms == 65000)
assert(#p.guard_decisions == 0 and #p.tool_outcomes == 0)

-- Every byte boundary must agree with a fresh scan, including a partial closer.
local bundle_lines = { "<!-- yap:events [" }
for i, event in ipairs(events) do
  bundle_lines[#bundle_lines + 1] = "  " .. vim.json.encode(event) .. (i < #events and "," or "")
end
bundle_lines[#bundle_lines + 1] = "] -->"
local multiline = table.concat(bundle_lines, "\n")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @assistant",
  '<!-- yap:tool {"id":"bundle","name":"bash","arguments":{}} -->',
  "result",
  "",
})
structure.parse(buf)
for i = 1, #multiline do
  local count = vim.api.nvim_buf_line_count(buf)
  local last = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1]
  vim.api.nvim_buf_set_lines(buf, count - 1, count, false, vim.split(last .. multiline:sub(i, i), "\n", { plain = true }))
  structure.mark_changed(buf, count - 1)
  p = structure.extend(buf)
  local fresh = structure.scan_lines(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  assert(vim.deep_equal(p, fresh), "incremental bundle mismatch at byte " .. i .. ": " .. vim.inspect(p))
  assert(#p.guard_decisions == (i == #multiline and 1 or 0), "partial bundle emitted events")
end
assert(p.regions[1].header_finish == 2 and p.regions[1].metadata_start == 4)
assert(#p.regions == 1, "bundle created a separate tool fold")
assert(#th.events(multiline) == 4 and #th.events(marker) == 4, "event helper lost a bundle")
local count = vim.api.nvim_buf_line_count(buf)
vim.api.nvim_buf_set_lines(buf, count, count, false, { "<!-- /yap:tool -->", "Done.", "# @user", "prompt" })
p = structure.extend(buf)
assert(#p.headings == 2 and p.headings[2].line == 12, vim.inspect(p.headings))
regions = structure.tool_regions(buf)
assert(regions[1].body_start == 3 and regions[1].body_finish == 3, vim.inspect(regions))
assert(vim.deep_equal(structure.last_answer(vim.api.nvim_buf_get_lines(buf, 0, -1, false)), { "Done." }))
assert(structure.strip_markers(multiline .. "\nprose") == "prose")

-- A killed bundle keeps its header/body boundary and needs comment repair.
vim.api.nvim_buf_set_lines(buf, 4, -1, false, { '  {"type":"tool_duration","ms":42},' })
p = structure.parse(buf)
assert(p.regions[1].header_finish == 2)
assert(structure.open_tail(buf).comment and structure.open_tail(buf).tool)
regions = structure.tool_regions(buf)
assert(regions[1].body_finish == 3)
vim.api.nvim_buf_set_lines(buf, 5, -1, false, { "# @user", "after interruption" })
p = structure.extend(buf)
assert(#p.headings == 2 and p.headings[2].line == 6, vim.inspect(p.headings))
assert(#p.tool_durations == 0)

print("OK tool event inside")
