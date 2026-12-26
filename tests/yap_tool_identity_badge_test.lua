local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
yap.setup({ model_groups = th.MOCK, nerd_font = true })
local badge = require("harness.ui.badge")
local buf = vim.api.nvim_create_buf(false, true)

local function sign_for(name, outcome)
  local lines = {
    ('<!-- yap:tool {"id":"t","name":"%s","arguments":{}} -->'):format(name),
    "result",
  }
  if outcome then
    lines[#lines + 1] = '<!-- yap:event {"type":"tool_outcome","outcome":"error"} -->'
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = "<!-- /yap:tool -->"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return badge.sign(buf, 1, #lines)
end

for name, icons in pairs({
  search = { "", "?" },
  glob = { "󰱽", "*" },
  fetch = { "", "↓" },
  models = { "󰘚", "M" },
  sessions = { "󰥔", "≡" },
}) do
  for i, icon in ipairs(icons) do
    yap.config.nerd_font = i == 1
    local sign = sign_for(name)
    assert(sign and sign.text == icon and sign.hl == "YapBadgeComment", name .. ": " .. vim.inspect(sign))
  end
end

yap.config.nerd_font = true
for _, name in ipairs({ "read", "edit", "write" }) do
  assert(sign_for(name) == nil, name .. " should have no identity icon")
end
local errored = sign_for("search", true)
assert(errored and errored.text == "" and errored.hl == "YapBadgeError", vim.inspect(errored))
print("OK tool identity badges")
