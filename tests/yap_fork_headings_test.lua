-- yap-test: mock_write
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local session = require("harness.session")
local buf = yap.new()
local header = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
for n, quoted in ipairs({
  { "```markdown", "# @user", "quoted request", "# @assistant", "quoted answer", "```" },
  {
    '<!-- yap:tool {"name":"read","args":{}} -->',
    "# @user",
    "quoted request",
    "# @assistant",
    "quoted answer",
    "<!-- /yap:tool -->",
  },
}) do
  local lines = vim.deepcopy(header)
  vim.list_extend(lines, {
    "completed question",
    "",
    "# @assistant",
    "",
    "completed answer",
    "",
    "# @user",
    "",
    "active question",
    "",
    "# @assistant",
    "",
    "partial response",
  })
  vim.list_extend(lines, quoted)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local original = th.lines(buf)
  local path = assert(session.fork(buf, "quoted-headings-" .. n, true))
  local result = table.concat(vim.fn.readfile(path), "\n")
  assert(result:find("completed answer", 1, true), "completed history lost")
  assert(not result:find("active question", 1, true), "active request leaked through quoted headings")
  assert(not result:find("partial response", 1, true), "partial response leaked through quoted headings")
  assert(not result:find("quoted request", 1, true), "quoted message leaked")
  assert(result:match("# @user%s*$"), "fresh user prompt missing")
  assert(th.lines(buf) == original, "fork changed running source")
end
print("OK fork quoted headings")
