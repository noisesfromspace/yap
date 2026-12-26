local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
th.boot({ model_groups = th.MOCK })
local allocate = require("harness.client.subagent_names").new_path
local paths = require("harness.path")
local words = {}
for _, line in ipairs(vim.fn.readfile(vim.env.YAP_ROOT .. "/data/subagent-names.txt")) do
  if line:match("^[a-z]+$") then
    assert(#line >= 3 and #line <= 6, line)
    for _, word in ipairs(words) do
      assert(not word:find(line, 1, true) and not line:find(word, 1, true), line .. "/" .. word)
    end
    words[#words + 1] = line
  end
end
assert(#words >= 300)
local dir = vim.fn.tempname()
local random = vim.uv.random
vim.uv.random = function(size)
  assert(size == 4)
  return string.char(0, 0, 0, 0)
end
local first = allocate(dir, "25-002")
assert(paths.session_name(first) == "25-002-" .. words[1])
local second = allocate(dir, "25-002")
assert(second ~= first, "reserved but unsaved directory reused")
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(buf, "/another-project/" .. words[3] .. "/session.md")
local third = allocate(dir, "25-002")
assert(paths.session_name(third) == "25-002-" .. words[4], "buffer in another project did not reserve its word")
for _, word in ipairs(words) do
  vim.fn.mkdir(dir .. "/25-002-" .. word, "p")
end
assert(paths.session_name(allocate(dir, "25-002")) == "25-002-" .. words[1] .. "2", "missing numbered fallback")
vim.uv.random = function(size)
  assert(size == 4)
  return string.char(0, 0, 1, 0)
end
assert(
  paths.session_name(allocate(dir, "25-003")) == "25-003-" .. words[257],
  "OS random bytes did not select the word"
)
vim.uv.random = random
vim.api.nvim_buf_delete(buf, { force = true })
vim.fn.delete(dir, "rf")
print("subagent names OK")
