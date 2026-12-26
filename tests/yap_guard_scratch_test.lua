local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap =
  th.boot({ plugin = true, sessions_dir = vim.fn.tempname(), model_groups = th.MOCK, bin = "/nonexistent-yap" })
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.hidden = 200, 60, true
local project = require("harness.path").session_dir(vim.fn.getcwd())
local parent_path = project .. "/25-01/01-001/session.md"
local child_path = project .. "/25-01/01-001-child/session.md"
local function save(path, extra)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(vim.list_extend({ "---", "provider: mock", "model: m1", "turns: 1" }, extra), path)
end
save(parent_path, { "description: scratch-parent", "---", "", "# @user", "", "parent transcript" })
save(child_path, {
  "agent: saved-scout",
  "subagent_parent: " .. vim.fn.fnamemodify(parent_path, ":h"),
  "---",
  "",
  "# @user",
  "",
  "saved child transcript",
  "",
})
local saved_text = vim.fn.readfile(child_path)
local parent = assert(require("harness.session.buffers").open(parent_path))
local invoking = yap.new({ hidden = true })
fm.update(invoking, { description = "scratch-invoking" })
local selected = yap.new({ hidden = true })
fm.update(selected, { description = "scratch-selected" })
local child = yap.new({ hidden = true, agent = "live-scout" })
vim.b[child].yap_subagent_parent = parent
work.remember(child, parent)
local editing = vim.api.nvim_get_current_win()
local ordinary = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(ordinary, 0, -1, false, { "ordinary editing buffer stays put" })
vim.api.nvim_win_set_buf(editing, ordinary)
assert(vim.fn.bufnr(child_path) == -1, "saved child unexpectedly loaded during discovery")
guard.toggle(invoking)
local boardwin, board = vim.api.nvim_get_current_win(), guard.buf(invoking)
local count = #vim.api.nvim_tabpage_list_wins(0)
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function select(label)
  vim.api.nvim_set_current_win(boardwin)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      vim.api.nvim_win_set_cursor(boardwin, { i, 0 })
      return
    end
  end
  error("missing scratch target: " .. label .. "\n" .. th.lines(board))
end
local function check_open(target)
  local scratchwin, scratch = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  assert(scratchwin ~= boardwin and scratchwin ~= editing, "scratch replaced Guard or editing window")
  assert(vim.b[scratch].yap_scratch_notes and vim.b[scratch].yap_owner == target, "scratch used wrong session owner")
  assert(vim.b[target].yap_scratch == scratch, "target did not adopt scratch")
  assert(
    vim.api.nvim_win_get_position(scratchwin)[1] > vim.api.nvim_win_get_position(boardwin)[1],
    "scratch not below Guard"
  )
  assert(vim.api.nvim_win_get_buf(boardwin) == board, "scratch replaced Guard")
  assert(vim.api.nvim_win_get_buf(editing) == ordinary, "scratch opened selected transcript in editing window")
  assert(th.lines(ordinary) == "ordinary editing buffer stays put", "scratch changed editing contents")
  assert(#vim.api.nvim_tabpage_list_wins(0) == count + 1, "scratch opened extra windows")
  assert(vim.fn.mode() == "n", "scratch entered insert mode")
  key((vim.g.mapleader or "\\") .. "s")
  assert(vim.api.nvim_get_current_win() == boardwin, "scratch close did not return to Guard")
  assert(#vim.api.nvim_tabpage_list_wins(0) == count, "scratch close left its window open")
end
select("Earlier subagents · 1")
key("<Tab>")
for _, open_key in ipairs({ "s", (vim.g.mapleader or "\\") .. "s" }) do
  for _, target in ipairs({ { "scratch-selected", selected }, { "live-scout", child } }) do
    select(target[1])
    key(open_key)
    check_open(target[2])
  end
  -- A metadata-only child must be adopted without revealing its transcript.
  select("saved-scout")
  key(open_key)
  local adopted = vim.fn.bufnr(child_path)
  assert(adopted > 0 and vim.api.nvim_buf_is_loaded(adopted) and vim.b[adopted].yap, "saved child not adopted")
  assert(vim.b[adopted].yap_path == child_path, "saved child adopted with wrong identity")
  assert(
    vim.deep_equal(vim.api.nvim_buf_get_lines(adopted, 0, -1, false), saved_text),
    "adoption changed saved transcript"
  )
  check_open(adopted)
  assert(vim.deep_equal(vim.fn.readfile(child_path), saved_text), "scratch modified saved transcript on disk")
  vim.api.nvim_buf_delete(adopted, { force = true, unload = true })
  guard.touch()
  assert(th.lines(board):find("Earlier subagents · 1", 1, true), "unloaded child did not return to Earlier")
  local children = require("harness.ui.work").rows()[1].children
  assert(vim.iter(children):any(function(node)
    return node.path == child_path and node.earlier
  end), "unloaded child remained in open tree")
end
print("OK Guard scratch keys route loaded and saved sessions without revealing transcripts")
