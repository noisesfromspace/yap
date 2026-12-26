local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ nerd_font = false, model_groups = th.MOCK, icons = { steer = "→" } })
local icons = yap.config.icons
assert(icons.running == "▶" and icons.stopped == "■" and icons.error == "✗" and icons.waiting == "◉")
assert(icons.idle == "○" and icons.done == "✓" and icons.approval == "⚠")
assert(icons.since == "" and icons.total == "" and icons.steer == "→")
assert(icons.context == "◔", "plain mode should use a plain context icon")
local state = require("harness.state")
local buf, other = yap.new(), vim.api.nvim_create_buf(false, true)
vim.b[other].yap = true
state.sessions[other] = true
state.awaiting[other] = true
local bar = yap.winbar(buf)
local rendered = vim.api.nvim_eval_statusline(bar, { winid = 0, use_winbar = true, maxwidth = 200 }).str
-- The overview island opens with the session's own id (its `:ls` token),
-- divided from the counts by the same │ the counts use among themselves.
local own_id = vim.fn.fnamemodify(vim.b[buf].yap_path, ":h:t")
assert(rendered:find("[", 1, true) and rendered:find("]", 1, true), "plain caps missing: " .. rendered)
assert(rendered:find(own_id, 1, true), "plain island lost its id: " .. rendered)
assert(rendered:find("◉1", 1, true) and rendered:find("○1", 1, true), "plain rollup counts wrong: " .. rendered)
assert(yap.overview(buf) == "◉1")
state.last_turn[buf] = { prompt = 23000, context_window = 250000 }
bar = yap.winbar(buf)
rendered = vim.api.nvim_eval_statusline(bar, { winid = 0, use_winbar = true, maxwidth = 200 }).str
assert(rendered:find("◔ 9%", 1, true), "plain context percentage missing: " .. rendered)
assert(
  not rendered:find("▊", 1, true) and not rendered:find("░", 1, true),
  "plain gauge cells survived: " .. rendered
)
state.running[buf] = {}
bar = yap.winbar(buf)
assert(bar:find("▶1", 1, true), "current running session missing from the rollup: " .. bar)
assert(not bar:find("○1", 1, true), "current running session still counted as idle: " .. bar)
local plain_frames = require("harness.ui.spinner").plain_spinner_frames
local shown = false
for _, frame in ipairs(plain_frames) do
  shown = shown or bar:find("%#YapBusySpin#" .. frame, 1, true) ~= nil
end
assert(shown, "plain spinner missing: " .. bar)
assert(not bar:find(vim.fn.nr2char(0xEE4B), 1, true), "Nerd Font spinner in plain mode: " .. bar)
local glyphs = require("harness.ui.picker").glyphs()
assert(
  glyphs.steer == nil and glyphs.running == "▶",
  "picker did not use configured plain icon: " .. vim.inspect(glyphs)
)
yap.config.icons.running = "CUSTOM"
assert(require("harness.ui.picker").status(buf) == "CUSTOM", "saved picker ignored custom icon override")
state.running[buf] = nil
state.awaiting[other] = nil
print("OK plain_icons")
