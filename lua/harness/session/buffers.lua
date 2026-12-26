local M = {}

local state = require("harness.state")
local util = require("harness.util")
local config = require("harness.config")
local document = require("harness.model.document")
local frontmatter = require("harness.model.frontmatter")
local audit = require("harness.client.audit")
local winbar = require("harness.ui.winbar")
local paths = require("harness.path")
local session = require("harness.session")
local system = require("harness.client.system")
local lsp = require("harness.client.lsp")
local picker = require("harness.ui.picker")

local running = state.running

local function harness()
  return require("harness")
end

-- A transcript is not code: its window drops the number columns
-- (line_numbers = true keeps them), keeps cursorline off (read-only drawers
-- enable it and their windows are reusable via :e and the session picker) and
-- narrows the sign column to the gutter the fold badges need. Badges live in
-- the sign column, so a window that disables it entirely would hide them; the
-- badge 'statuscolumn' pads them one cell, which centers a one-cell badge and
-- keeps a two-cell badge's glyph aligned under the winbar's state icon without
-- the extra trailing cell of a symmetric pad. Wrapping that pad in SignColumn
-- keeps the whole gutter one background instead of a LineNr-tinted one.
--
-- All of these are window-local and outlive the buffer in a window, so a
-- window that showed a session gets its own values back when another buffer
-- takes it over. Each write is scoped to its window: `vim.wo[win].x = v` is
-- `:set`, not `:setlocal` (:h vim.wo), and would change the global default.
local styled = {} -- window id -> window-local option values the styling replaced

local function style_window(win)
  local want
  if not harness().config.line_numbers then
    want = {
      cursorline = false,
      number = false,
      relativenumber = false,
      signcolumn = "yes:1",
      statuscolumn = "%#SignColumn# %s",
    }
  else
    want = { cursorline = false, signcolumn = "yes:2", statuscolumn = "" }
  end
  if not styled[win] then
    local saved, inherited = {}, true
    for name in pairs(want) do
      saved[name] = vim.wo[win][name]
      inherited = inherited and saved[name] == want[name]
    end
    if inherited then
      -- A window split off a session has no unstyled state: use the defaults.
      for name in pairs(want) do
        saved[name] = vim.api.nvim_get_option_value(name, { scope = "global" })
      end
    end
    styled[win] = saved
  end
  for name, value in pairs(want) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
end

local function unstyle_window(win)
  local saved = styled[win]
  if not saved then
    return
  end
  styled[win] = nil
  for name, value in pairs(saved) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
end

-- Re-applied on every window enter: a fresh split inherits the source
-- window's settings, not the session's. Non-session buffers get their window
-- back. The event names the buffer, so style the windows that show it.
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = vim.api.nvim_create_augroup("YapSessionWindow", { clear = true }),
  callback = function(ev)
    for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do
      if vim.b[ev.buf].yap then
        vim.bo[ev.buf].buflisted = true
        style_window(win)
      else
        unstyle_window(win)
      end
    end
  end,
})

local function setup_buffer(buf)
  -- Mark the buffer as a yap conversation BEFORE the filetype triggers the
  -- LSP's FileType autocommand, so the LspAttach guard in M.setup can see it.
  -- A session buffer is not code: markdown LSPs (semantic tokens, inlay hints)
  -- add per-redraw cost on a large session and buy nothing (R-buffer-only-state).
  vim.b[buf].yap = true
  state.sessions[buf] = true
  -- Track unsaved text more reliably than 'modified' (which can be false while
  -- the buffer still diverges from disk): any line change marks the buffer
  -- dirty, save() clears it, and BufHidden uses it to skip clean buffers.
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      vim.b[buf].yap_dirty = true
    end,
    on_reload = function()
      vim.b[buf].yap_dirty = false -- reloaded from disk: buffer now matches the file
    end,
  })
  -- Native :write uses the session save path, including pending :file renames.
  -- An explicit target (`:w /somewhere/else.md`) is the user moving the
  -- transcript: the session adopts the new path (data_dir tie stays put),
  -- rather than silently ignoring the command and writing to the old one.
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buf = buf,
    callback = function(ev)
      local target = ev.file
      if target and target ~= "" and target ~= (vim.b[buf].yap_path or "") then
        target = vim.fn.fnamemodify(target, ":p")
        if target:match("%.md$") then
          vim.b[buf].yap_path = target
          pcall(vim.api.nvim_buf_set_name, buf, target)
          require("harness.client.lsp").attach(buf)
        end
      end
      session.save(buf)
    end,
  })
  -- Opening a saved session (:edit) sets the filetype before setup_buffer
  -- runs, so a markdown client may already be attached; detach it from this
  -- buffer (buffer-locally, so a shared server keeps serving other files).
  -- The yap client is the exception: it is re-attached below.
  if vim.lsp and vim.lsp.get_clients then
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
      if not lsp.is_yap_client(client.id) then
        pcall(vim.lsp.buf_detach_client, buf, client.id)
      end
    end
  end
  lsp.attach(buf)

  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = not picker.agent(nil, buf) or #vim.fn.win_findbuf(buf) > 0
  vim.b[buf].minidiff_disable = true

  -- BufWinEnter fired before this buffer was flagged as a session, so style
  -- the entry window explicitly; the autocmd covers later windows.
  if vim.api.nvim_get_current_buf() == buf then
    style_window(vim.api.nvim_get_current_win())
  end

  -- Apply the highlight policy (markdown syntax instead of the treesitter
  -- highlighter). Applied here as well as deferred below: setting 'filetype'
  -- above has already run the FileType autocommands synchronously, so this pass
  -- cannot be lost if the scheduled one is dropped.
  require("harness.session.highlight").apply(buf)
  -- Deferred so a FileType handler that starts the highlighter later is also
  -- stopped: ftplugin/markdown.lua starts it, and the policy keeps the parser
  -- (touchup reads the tree) while stopping the highlighter.
  vim.schedule(function()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    require("harness.session.highlight").apply(buf)
  end)

  local keys = harness().config.keymaps
  local map = function(mode, lhs, rhs, desc)
    if lhs == "" then
      return
    end
    vim.keymap.set(mode, lhs, rhs, { buf = buf, silent = true, desc = desc })
  end
  for key, backwards in pairs({ ["]y"] = false, ["[y"] = true }) do
    map("n", key, function()
      require("harness.ui.guard").cycle_session(backwards)
    end, "yap: switch to next/previous Board session")
  end
  map("n", keys.send, harness().send, "yap: send")
  map("i", keys.send, function()
    vim.cmd.stopinsert()
    harness().send()
  end, "yap: send")
  map("n", keys.stop, function()
    harness().stop(buf, { focus = true })
  end, "yap: stop in-flight request")
  map("n", keys.change_model, function()
    harness().change_model()
  end, "yap: change model")
  map("n", keys.live, function()
    harness().live()
  end, "yap: live tool output")
  map("n", keys.symbols, function()
    harness().symbols()
  end, "yap: messages (newest first)")
  map("n", keys.scratch, function()
    harness().scratch_toggle()
  end, "yap: toggle scratch")
  map("n", keys.insert, function()
    harness().insert()
  end, "yap: insert template")
  map("i", keys.insert, function()
    vim.cmd.stopinsert()
    harness().insert()
  end, "yap: insert template")
  map("n", keys.help, function()
    harness().show_keymaps(buf)
  end, "yap: show shortcuts")
  require("harness.ui.fold").setup_buffer(buf, keys)
  require("harness.ui.textobj").setup_buffer(buf, keys)

  -- Self-evaluating winbar: a pure function of buffer state, refreshed
  -- by Neovim on every redraw. 'winbar' is window-local, so only set it when
  -- the buffer is already in the current window; a hidden buffer (a subagent,
  -- or :YapEval's session before its split opens) would otherwise stamp the
  -- yap bar onto whichever window happens to be current. The caller that
  -- shows the buffer sets it (see eval.lua and fork()).
  if vim.api.nvim_get_current_buf() == buf then
    winbar.apply(0)
  end
end

--- Open a new yap session buffer.
function M.new(opts)
  opts = opts or {}
  local buf
  if opts.hidden then
    -- Delegated agents stay in an unlisted file-backed buffer without
    -- disturbing the focused window.
    buf = vim.api.nvim_create_buf(false, false)
  else
    -- `enew` switches this window's buffer, which E1513 forbids while
    -- 'winfixbuf' is set — a mini.files explorer window pins its buffer.
    util.with_winfixbuf_off(vim.api.nvim_get_current_win(), function()
      vim.cmd("enew")
    end)
    buf = vim.api.nvim_get_current_buf()
  end
  if opts.system then
    vim.b[buf].yap_system = opts.system
  end
  if opts.agent then
    vim.b[buf].yap_agent = opts.agent
  end
  if opts.tools then
    vim.b[buf].yap_tools = opts.tools
  end
  if opts.path then
    -- Normalize so a relative path or `~` resolves against the project, never
    -- yap's data root; an already-absolute path passes through. The buffer is
    -- then file-backed at a stable location before the first save.
    local path = vim.fn.fnamemodify(opts.path, ":p")
    vim.b[buf].yap_path = path
    vim.api.nvim_buf_set_name(buf, path)
    -- A transcript outside yap's sessions root keeps its audit log and assets
    -- in a central data directory; one inside it keeps them beside it.
    -- Recorded in frontmatter so the .md can move anywhere and still find
    -- its sidecars.
    if paths.under_sessions_root(path) then
      vim.b[buf].yap_data_dir = vim.fn.fnamemodify(path, ":h")
    else
      vim.b[buf].yap_data_dir = paths.new_data_dir(vim.fn.getcwd())
    end
  end
  local provider, model = config.session_combo()
  vim.b[buf].yap_provider = opts.provider or provider
  vim.b[buf].yap_model = opts.model or model
  vim.b[buf].yap_project_cwd = vim.fs.normalize(vim.fn.getcwd())

  local lines = { "# @system", "" }
  vim.list_extend(lines, vim.split(vim.b[buf].yap_system or system.prompt(), "\n", { plain = true }))
  vim.list_extend(lines, { "", "# @user", "" })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  frontmatter.sync(buf) -- prepend the session's model state (R-buffer-only-state: it lives in the buffer)
  -- Create the session file up front so the buffer is file-backed from
  -- the start: `:file` names the session immediately, before the first
  -- reply. The LSP guard in setup_buffer keeps markdown clients off it
  -- regardless of the .md extension.
  session.save(buf) -- assigns yap_data_dir for the chosen location
  frontmatter.sync(buf) -- record it (and the model state) in the transcript
  session.save(buf) -- write again so the file carries the frontmatter from day one
  require("harness.client.scratch").ensure_file(buf)
  -- Create the session's live tool tail now (empty until a tool runs), before
  -- any :file rename or tool run.
  audit.ensure(buf)
  if not opts.hidden then
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(buf), 0 })
  end

  setup_buffer(buf)

  return buf
end

-- Subagent spawning and child teardown live in harness.client.subagent.

local function adoption_error(buf, path, message)
  -- Reject before setting session state: an external transcript without a
  -- recorded sidecar directory cannot be resumed safely or repaired by
  -- allocating a new one.
  vim.b[buf].yap_path = nil
  vim.b[buf].yap_resume_pending = nil
  vim.b[buf].yap_data_dir = nil
  vim.notify(
    "yap: cannot adopt "
      .. path
      .. ": "
      .. message
      .. ". Add a data_dir pointing to its existing sidecars, or move the transcript under the Yap sessions directory and reopen it.",
    vim.log.levels.ERROR
  )
  return nil
end

--- Open a saved session file as a yap buffer.
--- Turn a session-file buffer into a managed yap buffer: listed (except agents),
--- keymapped, live tool tail attached, model combo resumed from
--- frontmatter. Shared by sessions()/history() resume and by directly opening
--- a file under the configured sessions directory.
local function adopt(buf, path)
  if vim.b[buf].yap then
    require("harness.ui.work").discover(buf)
    return buf
  end
  local e = frontmatter.end_line(buf)
  local fm = e and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false)) or nil
  if
    not paths.under_sessions_root(path)
    and fm
    and fm.provider
    and fm.provider ~= ""
    and fm.model
    and fm.model ~= ""
  then
    if not fm.data_dir or fm.data_dir == "" then
      return adoption_error(buf, path, "external provider/model transcript is missing data_dir")
    end
  end
  vim.b[buf].yap_path = path
  vim.b[buf].yap_resume_pending = true
  -- Resume durable per-session state from frontmatter. The originating cwd
  -- is recovered from the session's directory slug; the data directory is
  -- recorded in frontmatter. Inside the sessions root the sidecars sit
  -- beside the transcript, so the parent wins over the record — a directory
  -- rename keeps working. Outside it the recorded data_dir is the tie: the
  -- transcript may have been moved to any path and still finds its audit log
  -- and assets.
  vim.b[buf].yap_project_cwd = paths.project_cwd(path)
  if paths.under_sessions_root(path) then
    vim.b[buf].yap_data_dir = vim.fn.fnamemodify(path, ":h")
  elseif fm and fm.data_dir and fm.data_dir ~= "" then
    vim.b[buf].yap_data_dir = paths.expand_home(fm.data_dir)
  end
  if fm then
    if fm.provider and fm.provider ~= "" and fm.model and fm.model ~= "" then
      vim.b[buf].yap_provider = fm.provider
      vim.b[buf].yap_model = fm.model
    end
    if fm.tools then
      vim.b[buf].yap_tools = fm.tools
    end
    if fm.kind then
      vim.b[buf].yap_kind = fm.kind
    end
    if fm.agent then
      vim.b[buf].yap_agent = fm.agent
    end
  end
  -- A reopened session that ended on `# @user` awaits the next reply;
  -- seed the overview hint so it counts before its first send here.
  winbar.seed_awaiting(buf)
  winbar.seed_error(buf)
  setup_buffer(buf)
  document.ensure_prompt_blank(buf)
  require("harness.client.scratch").ensure_file(buf)
  audit.ensure(buf) -- the live tool tail (empty until a tool runs)
  audit.seed_session_usage(buf) -- durable all-time totals from the audit log
  require("harness.ui.work").discover(buf)
  return buf
end
M.adopt = adopt

--- Switch the current window's buffer, briefly clearing `winfixbuf` so a
--- window fixed to its buffer can still be redirected (E1513).
local function switch_buf(buf)
  util.with_winfixbuf_off(vim.api.nvim_get_current_win(), function()
    vim.api.nvim_set_current_buf(buf)
  end)
end

--- Re-apply the yap winbar on the current window when it now shows a session.
--- A buffer switch resets the window-local 'winbar' to its global default, and
--- a hidden session (a subagent) is created without ever being current, so its
--- first showing has no bar until the caller that shows it sets one (see
--- eval.lua and fork()). Every focus path lands here.
local function apply_session_winbar(buf)
  if vim.b[buf].yap then
    winbar.apply(0)
  end
end

--- Focus an already-loaded buffer: jump to an existing window, otherwise
--- show it in the current one.
local function focus_buf(buf)
  local wins = vim.fn.win_findbuf(buf)
  if wins[1] then
    vim.api.nvim_set_current_win(wins[1])
  else
    switch_buf(buf)
  end
  apply_session_winbar(buf)
end

--- Load `path` into the current window, briefly clearing `winfixbuf` so a
--- window fixed to its buffer can still be redirected by `:edit` (E1513).
--- The read is pinned to utf-8 (see yap_encoding_test.lua).
local function edit_buf(path)
  util.with_winfixbuf_off(vim.api.nvim_get_current_win(), function()
    vim.cmd("edit ++enc=utf-8 " .. vim.fn.fnameescape(path))
  end)
  local buf = vim.api.nvim_get_current_buf()
  -- A lossy read (that stray byte became `?`) makes Vim mark the buffer
  -- 'readonly' to protect the file. Repairing it is the point here, and yap
  -- saves sessions with :write!, which would otherwise warn W10 on every save.
  -- A file that really is unwritable keeps its flag.
  if vim.bo[buf].readonly and vim.fn.filewritable(path) == 1 then
    vim.bo[buf].readonly = false
  end
end

--- Fork the in-memory transcript into an independent managed session. Keep
--- the source buffer (and any running process) attached to its original path.
--- bufload adopts the new file; switching buffers instead of :edit also works
--- when the source has unsaved edits (ordinary :edit would raise E37).
function M.fork(name)
  local source = vim.api.nvim_get_current_buf()
  if not vim.b[source].yap then
    return nil, ":YapFork only works in a yap session"
  end
  local path, err = session.fork(source, name, running[source] ~= nil)
  if not path then
    return nil, err
  end
  if not running[source] then
    session.save(source)
  end
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  focus_buf(buf)
  adopt(buf, path)
  vim.b[buf].yap_resume_pending = nil -- creation is a fork, not a reopen
  -- bufload may have adopted the fork while the source was still current;
  -- winbar is window/buffer-local, so set it on the now-visible fork too.
  winbar.apply(0)
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(buf), 0 })
  return path
end

--- Find an unshared data directory inside Yap's storage. A portable
--- transcript can record an arbitrary data_dir, which is not authority to
--- delete project files. Resolve symlinks before checking the boundary.
local function deletable_data_dir(buf, path)
  local root = vim.uv.fs_realpath(paths.sessions_root())
  local dir = vim.uv.fs_realpath(paths.data_dir(buf))
  if not root or not dir or dir:sub(1, #root + 1) ~= root .. "/" then
    return
  end
  local transcript = vim.uv.fs_realpath(path) or path
  for name, kind in vim.fs.dir(dir) do
    if kind ~= "directory" and name ~= "notes.md" and name:match("%.md$") and dir .. "/" .. name ~= transcript then
      return
    end
  end
  for other in pairs(state.sessions) do
    if other ~= buf and vim.api.nvim_buf_is_loaded(other) and vim.uv.fs_realpath(paths.data_dir(other)) == dir then
      return
    end
  end
  return dir
end

--- Wipe the current session before unlinking its files so buffer teardown
--- cannot save the transcript or dispatch a queued scratch message afterward.
function M.delete()
  local buf = vim.api.nvim_get_current_buf()
  local path = paths.session_path(buf)
  if not vim.b[buf].yap or not path then
    return nil, ":YapDelete only works in a yap session"
  end
  if running[buf] then
    return nil, "stop the running turn before deleting the session"
  end
  local dir = deletable_data_dir(buf, path)
  -- The session's cache folder (regenerable scratch: downloads, build trees,
  -- the sandbox's /tmp) maps one-to-one to the data dir and goes with it —
  -- otherwise a deleted session leaves gigabytes under ~/.cache/yap/sessions.
  -- Resolved before the buffer is wiped, since it derives from its data dir.
  local cache = dir and paths.cache_dir(buf)
  local notes
  if dir then
    local notes_path = paths.notes_path(buf)
    for _, other in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(other) == notes_path then
        notes = other
        break
      end
    end
  end
  local ok, err = pcall(function()
    vim.api.nvim_buf_delete(buf, { force = true })
    if notes and vim.api.nvim_buf_is_valid(notes) then
      vim.api.nvim_buf_delete(notes, { force = true })
    end
  end)
  if not ok then
    return nil, "cannot wipe session buffers: " .. err
  end
  if dir then
    for _, name in ipairs({ "notes.md", "audit.jsonl", "assets" }) do
      local sidecar = dir .. "/" .. name
      local stat, stat_err, code = vim.uv.fs_lstat(sidecar)
      if (not stat and code ~= "ENOENT") or (stat and vim.fn.delete(sidecar, name == "assets" and "rf" or "") ~= 0) then
        return nil, "cannot delete " .. sidecar .. (stat_err and (": " .. stat_err) or "")
      end
    end
  end
  local deleted, unlink_err, code = vim.uv.fs_unlink(path)
  if not deleted and code ~= "ENOENT" then
    return nil, "cannot delete transcript: " .. unlink_err
  end
  if dir then
    if cache ~= dir and vim.uv.fs_lstat(cache) and vim.fn.delete(cache, "rf") ~= 0 then
      return nil, "cannot delete " .. cache
    end
    vim.uv.fs_rmdir(dir) -- leave the directory if it still holds other files
  end
  return true
end

--- Open a saved session file as a yap buffer.
function M.open(path)
  local buf = vim.fn.bufnr(vim.fn.fnamemodify(path, ":p"))
  if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
    -- The in-memory buffer is the source of truth: reuse it even when it is
    -- not flagged 'modified'. `:edit` would re-read the file from disk and
    -- discard text typed but not yet persisted — and 'modified' can be false
    -- while the buffer still holds such text (the flag does not capture every
    -- in-memory-vs-disk divergence a session can reach).
    focus_buf(buf)
    return adopt(buf, path)
  end
  edit_buf(path)
  return adopt(vim.api.nvim_get_current_buf(), path)
end

-- Reachable from the facade/setup and from sessions.lua (focus_buf).
M.switch_buf = switch_buf
M.focus_buf = focus_buf

return M
