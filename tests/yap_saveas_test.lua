-- yap-test: mock_write
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

-- Run from a throwaway project directory so its permissions are what we
-- assert on (a concurrent test must never chmod the repo root).
local project = vim.fn.tempname()
vim.fn.mkdir(project, "p")
vim.cmd("cd " .. vim.fn.fnameescape(project))

local before_perm = vim.fn.getfperm(project)

-- Yap's write handler must not swallow ordinary project file writes.
local ordinary = project .. "/ordinary.md"
vim.cmd("edit " .. vim.fn.fnameescape(ordinary))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "ordinary content" })
vim.cmd("write")
assert(vim.fn.readfile(ordinary)[1] == "ordinary content", "ordinary :write was intercepted by Yap")
assert(not vim.bo.modified, "ordinary buffer remains modified after :write")

local buf = yap.new()
local session_path = vim.b[buf].yap_path
local session_dir = vim.fn.fnamemodify(session_path, ":h")

-- A `:file` rename re-roots into the session directory, keeping the new
-- basename as the session title, and never writes into the project cwd.
vim.cmd("file my-title.md")
require("harness.session").save(buf)
local renamed = session_dir .. "/my-title.md"
assert(vim.b[buf].yap_path == renamed, "save() did not keep the renamed basename")
assert(vim.api.nvim_buf_get_name(buf) == renamed, "buffer name not re-pointed to the renamed transcript")
assert(vim.fn.filereadable(renamed) == 1, "renamed transcript not written")
assert(vim.fn.filereadable(session_path) == 0, "stale session.md left behind")
assert(vim.fn.getfperm(project) == before_perm, "project directory permissions changed after :file")
assert(require("harness.session").file_title(renamed) == "my-title", "filename title missing")

-- Native :w does not call session.save(), but it must still re-root a
-- relative :file rename before writing.
vim.cmd("file native-write.md")
vim.cmd("write")
local native_renamed = session_dir .. "/native-write.md"
assert(vim.api.nvim_buf_get_name(buf) == native_renamed, "native :w did not re-root :file")
assert(vim.b[buf].yap_path == native_renamed, "native :w lost the session path")
assert(vim.fn.filereadable(native_renamed) == 1, "native :w did not write in the session directory")
assert(vim.fn.filereadable(project .. "/native-write.md") == 0, "native :w created a transcript in :pwd")

-- :saveas also re-roots into the session directory, keeping the basename.
local copy_target = vim.fn.tempname() .. ".md"
vim.cmd("saveas " .. vim.fn.fnameescape(copy_target))
require("harness.session").save(buf)
vim.fn.delete(copy_target)
local saveas_renamed = session_dir .. "/" .. vim.fn.fnamemodify(copy_target, ":t")
assert(vim.api.nvim_buf_get_name(buf) == saveas_renamed, ":saveas re-rooted the session")
assert(vim.fn.getfperm(project) == before_perm, "project directory permissions changed after :saveas")

local session = require("harness.session")
local source = vim.b[buf].yap_path
local collision = session_dir .. "/occupied.md"
local occupied = { "unrelated transcript", "must survive" }
vim.fn.writefile(occupied, collision)
local data_dir = vim.b[buf].yap_data_dir
local function preserved()
  assert(vim.deep_equal(vim.fn.readfile(collision), occupied), "collision destination changed")
  assert(vim.fn.filereadable(source) == 1, "collision deleted source")
  assert(vim.b[buf].yap_path == source, "collision changed session identity")
  assert(vim.api.nvim_buf_get_name(buf) == source, "collision left buffer under destination name")
  assert(vim.b[buf].yap_data_dir == data_dir, "collision changed sidecars")
end
for _, command in ipairs({
  "file occupied.md",
  "saveas " .. vim.fn.fnameescape(collision),
  "saveas! " .. vim.fn.fnameescape(collision),
}) do
  local source_lines = vim.fn.readfile(source)
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "unsaved text before " .. command })
  local buffer_lines = th.lines(buf)
  pcall(vim.cmd, command)
  preserved()
  assert(vim.deep_equal(vim.fn.readfile(source), source_lines), "rejection wrote the source")
  assert(th.lines(buf) == buffer_lines, "rejection lost unsaved text")
  session.save(buf)
  preserved()
  vim.cmd("write")
  preserved()
end

-- A saveas outside the session can collide only after its basename is re-rooted.
local external = project .. "/occupied.md"
pcall(vim.cmd, "saveas " .. vim.fn.fnameescape(external))
preserved()
assert(vim.fn.filereadable(external) == 0, "rejected saveas still wrote its external destination")

-- Also reject a late reconciliation after saveas has already written a copy.
vim.cmd("noautocmd saveas " .. vim.fn.fnameescape(external))
local written_copy = vim.fn.readfile(external)
local saved, err = session.save(buf)
assert(not saved and err, "direct save accepted a colliding pending rename")
preserved()
assert(vim.deep_equal(vim.fn.readfile(external), written_copy), "late rejection changed saveas copy")

local late_target = session_dir .. "/already-written.md"
vim.cmd("noautocmd saveas " .. vim.fn.fnameescape(late_target))
local late_copy = vim.fn.readfile(late_target)
local late_saved, late_err = session.save(buf)
assert(not late_saved and late_err, "late canonical collision was accepted")
preserved()
assert(vim.deep_equal(vim.fn.readfile(late_target), late_copy), "late collision changed destination")

-- A destination appearing between reconciliation and exclusive creation wins.
local raced = session_dir .. "/raced.md"
vim.cmd("noautocmd file " .. vim.fn.fnameescape(raced))
local fs_open = vim.uv.fs_open
vim.uv.fs_open = function(path, flags, mode)
  if path == raced and flags == "wx" then
    vim.fn.writefile({ "concurrent destination" }, raced)
  end
  return fs_open(path, flags, mode)
end
local ok, result, race_err = pcall(session.save, buf)
vim.uv.fs_open = fs_open
assert(ok and not result and race_err, "exclusive rename creation did not reject a race")
preserved()
assert(vim.fn.readfile(raced)[1] == "concurrent destination", "rename overwrote racing destination")

-- An unloaded name can still be owned by another Neovim buffer.
local reserved = session_dir .. "/reserved.md"
local reserved_buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(reserved_buf, reserved)
pcall(vim.cmd, "file reserved.md")
preserved()
assert(vim.api.nvim_buf_get_name(reserved_buf) == reserved, "rename stole another buffer's identity")
vim.api.nvim_buf_delete(reserved_buf, { force = true })

print("OK saveas-guard")
