local view = require("harness.ui.view")

local M = {}

local frontmatter = require("harness.model.frontmatter")
local event = require("harness.model.event")
local structure = require("harness.model.structure")
local util = require("harness.util")
local paths = require("harness.path")
local picker = require("harness.ui.picker")

--- The live icon table (nerd font glyphs, or the plain-Unicode fallback set by
--- setup()). Read through require("harness") at call time so a later setup()
--- override is visible; session.lua cannot require harness at load (circular).
local function icons()
  return require("harness").config.icons
end

--- Stamp `turns` before the buffer is written (R-frontmatter). Skipped
--- when unchanged or with no frontmatter; `updated_at` is touch()'s job.
local function stamp_turns(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local e = frontmatter.block_end(lines)
  if not e then
    return
  end
  local fm = frontmatter.parse(lines)
  if not fm then
    return
  end
  local turns = 0
  for i = e + 1, #lines do
    if lines[i]:match("^# @assistant%s*$") then
      turns = turns + 1
    end
  end
  if fm.turns == turns then
    return -- unchanged: skip the rewrite so an untouched frontmatter stays clean
  end
  fm.turns = turns
  frontmatter.write(buf, e, fm)
end

--- Stamp `updated_at` (R-frontmatter: last completed turn, not last write);
--- sync() initializes it to the creation time.
function M.touch(buf)
  local e = frontmatter.block_end(buf)
  if not e then
    return
  end
  local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false))
  if not fm then
    return
  end
  local updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
  if fm.updated_at == updated_at then
    return
  end
  fm.updated_at = updated_at
  frontmatter.write(buf, e, fm)
end

local function restore_name(buf, path)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd keepalt file " .. vim.fn.fnameescape(path))
  end)
end

--- Keep a pending :file/:saveas basename inside the session directory.
--- Return path, previous (false when unchanged), or nil, false, error.
--- Ordinary saves never call set_name (it resets alternate-buffer tracking).
function M.reconcile_name(buf)
  local path = vim.b[buf].yap_path
  if not path then
    return nil, false
  end
  local bufname = vim.api.nvim_buf_get_name(buf)
  if bufname == path or bufname == "" or bufname:match("^%a+://") then
    return path, false
  end
  local base = vim.fn.fnamemodify(bufname, ":t")
  if base == "" or base == "notes.md" or not base:match("%.md$") then
    return path, false
  end
  local renamed = vim.fn.fnamemodify(path, ":h") .. "/" .. base
  if renamed == path then
    restore_name(buf, path)
    return path, false
  end
  if vim.uv.fs_lstat(renamed) then
    restore_name(buf, path)
    return nil, false, "yap: rename refused; destination exists: " .. renamed
  end
  local ok, err = pcall(restore_name, buf, renamed)
  if not ok then
    restore_name(buf, path)
    return nil, false, "yap: rename refused: " .. tostring(err)
  end
  vim.b[buf].yap_path = renamed
  return renamed, path
end

--- Write the buffer to its session file, creating one (named after the current
--- time) on first save. Also called when a buffer is opened so the session is
--- file-backed from the start. Renames the buffer to the file so `:w` works as
--- expected. The write goes through `write!` (not writefile()), so the buffer
--- owns the file — mtime bookkeeping is set, `:w` keeps working, no E13 — and
--- 'modified' is cleared, so a clean buffer prompts nothing on exit.
function M.save(buf, previous_path)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- A session buffer is a normal file-backed buffer; a nofile/scratch buffer
  -- carrying yap_path (e.g. a test fixture) cannot be :write'd and must be
  -- skipped rather than erroring E382.
  if vim.bo[buf].buftype ~= "" then
    return
  end
  local path = vim.b[buf].yap_path
  if not path then
    local dir = paths.session_dir(vim.fn.getcwd())
    paths.ensure_session_dir(dir)
    path = paths.new_session_path(dir)
    vim.b[buf].yap_path = path
    pcall(vim.api.nvim_buf_set_name, buf, path)
  end
  -- A relative :file rename has not fired BufFilePost yet when save() is
  -- called directly afterwards. Reconcile it before choosing the write path.
  previous_path = previous_path or vim.b[buf].yap_path
  local reconciled, _, rename_err = M.reconcile_name(buf)
  if rename_err then
    return nil, rename_err
  end
  path = reconciled or path
  if path ~= previous_path then
    local fd, err = vim.uv.fs_open(path, "wx", 384)
    if not fd then
      vim.b[buf].yap_path = previous_path
      restore_name(buf, previous_path)
      return nil, "yap: cannot create renamed transcript: " .. tostring(err)
    end
    vim.uv.fs_close(fd)
  end
  -- Where this session's sidecars live (audit log, assets): inside the
  -- sessions root it is the transcript's own parent. Recorded in frontmatter
  -- at creation and on later rewrites, so the .md can be moved out and still
  -- find them. Only the buffer var is touched here — save() never inserts
  -- lines into the transcript (R-blank-lines: sends only append).
  if not vim.b[buf].yap_data_dir or vim.b[buf].yap_data_dir == "" then
    if paths.under_sessions_root(path) then
      vim.b[buf].yap_data_dir = vim.fn.fnamemodify(path, ":h")
    else
      vim.b[buf].yap_data_dir = paths.new_data_dir(vim.fn.getcwd())
    end
  end
  stamp_turns(buf)
  local parent = vim.fn.fnamemodify(path, ":h")
  if paths.under_sessions_root(path) then
    paths.ensure_session_dir(parent)
  else
    vim.fn.mkdir(parent, "p") -- a project dir: create it, never chmod 0700
  end
  -- Pre-create the file 0600: `:write!` would create it 0644 under the umask
  -- and only the chmod below would narrow it, leaving a fresh transcript
  -- briefly world-readable. An existing file keeps its own mode.
  if vim.uv.fs_stat(path) == nil then
    local fd = vim.uv.fs_open(path, "wx", 384) -- 0600
    if fd then
      vim.uv.fs_close(fd)
    end
  end
  local view = vim.api.nvim_get_current_buf() == buf and vim.fn.winsaveview() or nil
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd keepjumps write!")
  end)
  -- The buffer now matches the file, so any pending unsaved-change flag is
  -- spent; the hide-save (BufHidden) reads it to skip clean buffers.
  vim.b[buf].yap_dirty = false
  -- The transcript routinely contains secrets (the model echoes config and
  -- keys into the conversation); keep it 0600 like the audit log. :write
  -- preserves the mode on later saves.
  vim.fn.setfperm(path, "rw-------")
  -- Write the new transcript before removing the old one. Moving the old
  -- file first would make native :write report E13 (file already exists).
  if path ~= previous_path and vim.fn.filereadable(previous_path) == 1 then
    vim.fn.delete(previous_path)
  end
  if view then
    vim.fn.winrestview(view)
  end
  require("harness.client.audit").rename(buf)
end

--- Copy the current in-memory transcript to a new session file. Do not rename
--- or save the source buffer: its process, tail viewer, and unsaved edits belong
--- to the original session. The caller opens the new file as a separate buffer.
--- An optional name is a basename; `.md` is added when omitted.
function M.fork(buf, name, running)
  local dir = paths.session_dir(vim.b[buf].yap_project_cwd or vim.fn.getcwd())
  local path
  if name and name ~= "" then
    if name == "." or name == ".." or name:find("[/\\]") then
      return nil, "fork name must be a filename, not a path"
    end
    if not name:match("%.md$") then
      name = name .. ".md"
    end
    path = paths.new_session_path(dir, name)
  else
    path = paths.new_session_path(dir)
  end
  paths.ensure_session_dir(dir)
  -- Exclusive creation prevents a named fork (or a rare generated-name
  -- collision) from replacing an existing session, even if it is empty.
  local fd, err = vim.uv.fs_open(path, "wx", 384) -- 0600
  if not fd then
    return nil, "cannot create fork: " .. err
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if running then
    -- send() has appended its in-progress # @assistant. Discard the
    -- current user/assistant pair and leave a fresh prompt.
    local headings = structure.scan_lines(lines).headings
    local current_assistant
    for i = #headings, 1, -1 do
      if headings[i].role == "assistant" then
        current_assistant = i
        break
      end
    end
    if current_assistant then
      for i = current_assistant - 1, 1, -1 do
        if headings[i].role == "user" then
          lines = vim.list_slice(lines, 1, headings[i].line - 1)
          while lines[#lines] == "" do
            table.remove(lines)
          end
          vim.list_extend(lines, { "", "# @user", "" })
          break
        end
      end
    end
  end
  local fm = frontmatter.parse(lines)
  local ending = fm and frontmatter.block_end(lines)
  local body_start = 1
  if fm and ending then
    local created = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local turns = 0
    for i = ending + 1, #lines do
      if lines[i]:match("^# @assistant%s*$") then
        turns = turns + 1
      end
    end
    local fork_fm = vim.tbl_extend("force", fm, {
      created_at = created,
      updated_at = created,
      turns = turns,
      forked_from = vim.fn.fnamemodify(vim.b[buf].yap_path, ":h"),
    })
    fork_fm.subagent_parent = nil
    -- A fork always lands under the sessions root, where sidecars live beside
    -- the transcript. Record its own directory as data_dir — never inherit
    -- the source's central one, or the fork's audit events would land in the
    -- source's log.
    fork_fm.data_dir = vim.fn.fnamemodify(path, ":h")
    fork_fm.cache_dir = paths.cache_dir_for(fork_fm.data_dir)
    local block = frontmatter.render(fork_fm)
    body_start = #block + 1
    vim.list_extend(block, vim.list_slice(lines, ending + 1))
    lines = block
  end
  -- A self-contained session carries its dropped photos with it: copy the
  -- source's assets folder and re-point the `file://` references at the copy.
  local src_assets = paths.assets_dir(buf)
  local src_cache = paths.cache_dir(buf)
  local dst_data = vim.fn.fnamemodify(path, ":h")
  local dst_assets = dst_data .. "/assets"
  local dst_cache = paths.cache_dir_for(dst_data)
  if vim.uv.fs_stat(src_assets) then
    paths.ensure_session_dir(dst_assets)
    local src_uri = vim.uri.from_fname(src_assets) .. "/"
    local dst_uri = vim.uri.from_fname(dst_assets) .. "/"
    for _, entry in ipairs(vim.fn.readdir(src_assets)) do
      local from = src_assets .. "/" .. entry
      local st = vim.uv.fs_stat(from)
      -- vim.fn.copy() is Vim's value-copy builtin and takes one argument;
      -- the filesystem copy is libuv's fs_copyfile.
      if st and st.type == "file" then
        local ok, copy_err = vim.uv.fs_copyfile(from, dst_assets .. "/" .. entry)
        if not ok then
          vim.uv.fs_close(fd)
          vim.fn.delete(path)
          return nil, "cannot copy fork asset: " .. tostring(copy_err)
        end
      end
    end
    for i, l in ipairs(lines) do
      lines[i] = l:gsub(vim.pesc(src_uri), function()
        return dst_uri
      end)
    end
  end
  -- Re-point :YapClear placeholders at the fork's own audit log. They embed
  -- the source's tilde audit path; the copy is append-only so line numbers
  -- match, but the path must follow the copy or deleting the parent dangles
  -- them.
  local src_audit_ref = vim.fn.fnamemodify(paths.audit_path(buf), ":~")
  local dst_audit_ref = vim.fn.fnamemodify(vim.fn.fnamemodify(path, ":h") .. "/audit.jsonl", ":~")
  if src_audit_ref ~= dst_audit_ref then
    for i, l in ipairs(lines) do
      lines[i] = l:gsub(vim.pesc(src_audit_ref), dst_audit_ref)
    end
  end
  -- The body may still name the source's assets or cache dir by absolute
  -- path (tool arguments, prose). Re-point those to the fork's own dirs so
  -- the forked session writes into its own workspace: a write to the source's
  -- dir would sit outside the fork's writable allowlist and trip the guard.
  -- The frontmatter block is skipped — its `forked_from` must keep naming the
  -- source.
  local function repoint(from, to)
    if from == to then
      return
    end
    for i = body_start, #lines do
      lines[i] = lines[i]:gsub(vim.pesc(from), function()
        return to
      end)
    end
  end
  repoint(src_assets, dst_assets)
  repoint(src_cache, dst_cache)
  local source = vim.uri.from_fname(vim.b[buf].yap_path)
  local marker = event.line("session_forked", "Session forked", { source = source })
  local headings = structure.scan_lines(lines).headings
  local tail = headings[#headings]
  if tail and tail.role == "user" then
    table.insert(lines, tail.line, "")
    table.insert(lines, tail.line, marker)
  else
    vim.list_extend(lines, { "", marker })
  end
  local written, write_err = vim.uv.fs_write(fd, table.concat(lines, "\n") .. "\n", 0)
  vim.uv.fs_close(fd)
  if not written then
    vim.fn.delete(path)
    return nil, "cannot write fork: " .. write_err
  end
  require("harness.client.scratch").ensure_file(vim.fn.fnamemodify(path, ":h"))
  -- A full transcript carries audit references and usage history. Copy the
  -- journal rather than moving it (as a buffer rename would): future turns
  -- in either session must never write into the other's audit log.
  local audit = paths.audit_path(buf)
  if vim.fn.filereadable(audit) == 1 then
    local dest = vim.fn.fnamemodify(path, ":h") .. "/audit.jsonl"
    paths.ensure_session_dir(vim.fn.fnamemodify(dest, ":h"))
    local copied, copy_err
    if running then
      local events, last_turn = {}, 0
      for _, line in ipairs(vim.fn.readfile(audit)) do
        events[#events + 1] = line
        local ok, ev = pcall(vim.json.decode, line)
        if ok and type(ev) == "table" and ev.type == "turn_end" then
          last_turn = #events
        end
      end
      -- Pre-create 0600 so writefile() (which would create 0644) never leaves
      -- a brief world-readable window on a file holding full args/results.
      local fd = vim.uv.fs_open(dest, "wx", 384) -- 0600
      if fd then
        vim.uv.fs_close(fd)
      end
      copied, copy_err = pcall(vim.fn.writefile, vim.list_slice(events, 1, last_turn), dest)
    else
      copied, copy_err = vim.uv.fs_copyfile(audit, dest)
    end
    if not copied then
      vim.fn.delete(path)
      return nil, "cannot copy fork audit: " .. tostring(copy_err)
    end
    vim.fn.setfperm(dest, "rw-------") -- the copied journal holds the same secrets
    -- Record the fork boundary in the copy: seed_session_usage restarts its
    -- running total at this marker, so the fork's all-time counter counts
    -- only this branch, not the history it was forked from.
    vim.fn.writefile({
      vim.json.encode({
        type = "session_forked",
        ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        forked_from = vim.fn.fnamemodify(vim.b[buf].yap_path, ":h"),
      }),
    }, dest, "a")
  end
  return path
end
-- Message bodies come from the shared structural parser, so a `# @user`
-- quoted inside a fenced result (or inside a marker region) is content, not a
-- message boundary. `lines` may be a short slice read from a file.
local function first_message(lines, role)
  return structure.role_body(lines, role, false)
end

local function last_message(lines, role)
  return structure.role_body(lines, role, true)
end

--- The trailing `# @user` body, re-reading the whole file only when a cheap
--- 200-line file slice was truncated and still showed no text. `full` marks
--- `lines` as already complete (a loaded buffer), so no re-read happens.
local function trailing_user(path, lines, full)
  local body = last_message(lines, "user")
  if not full and #lines == 200 and #body == 0 then
    body = last_message(vim.fn.readfile(path), "user")
  end
  return body
end

--- True when the trailing `# @user` message holds an unsent prompt. This is
--- what makes a "scheduled" prompt (typed, not yet sent) discoverable in the
--- history picker.
local function has_pending_user_text(path, lines, full)
  return #trailing_user(path, lines, full) > 0
end

--- A scaffold-only interactive eval: `:YapEval` with no selection and no
--- instruction seeds its `# @user` with just the auto-generated
--- `File: <name>` header. That header is context, not a prompt, so it must
--- not count as pending text or loaded visibility: the session stays hidden
--- until a real question is typed or a turn completes (which sets a
--- description). The header is the only way an empty eval differs from an
--- ordinary blank `:Yap` session, so its shape is matched here rather than
--- persisting a separate marker.
local function empty_eval_scaffold(fm, description, path, lines, full)
  if (fm and (fm.turns or 0) ~= 0) or description ~= "" then
    return false
  end
  local body = trailing_user(path, lines, full)
  return #body == 1 and body[1]:match("^File: ")
end

--- First task line for a subagent's stable picker identity.
function M.task(lines)
  for _, line in ipairs(first_message(lines, "user")) do
    if line:match("%S") then
      return line:gsub("^%s+", ""):gsub("%s+$", "")
    end
  end
end

--- Markdown preview of a session: the initial `# @user` message followed by
--- the last `# @assistant` answer, rendered in a scratch buffer with the
--- `markdown` filetype so pickers show it with normal syntax highlighting
--- instead of flat text. Returns the |vim.ui.select()| preview table
--- `{ buf = ... }`.
function M.preview(lines)
  local content = {}
  local user = first_message(lines, "user")
  local assistant = structure.last_answer(lines)
  if #user > 0 then
    content[#content + 1] = "## First message"
    content[#content + 1] = ""
    vim.list_extend(content, user)
  end
  if #assistant > 0 then
    if #content > 0 then
      content[#content + 1] = ""
      content[#content + 1] = "---"
    end
    content[#content + 1] = ""
    content[#content + 1] = "## Last answer"
    content[#content + 1] = ""
    vim.list_extend(content, assistant)
  end
  if #content == 0 then
    content = { "(no messages yet)" }
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, content)
  return { buf = buf, pos = { 1, 0 } }
end

--- The title a session's filename carries: the basename without `.md` when
--- the transcript was renamed away from the default `session.md`, else nil.
function M.file_title(path)
  local base = path and vim.fn.fnamemodify(path, ":t") or ""
  if base == "" or base == "session.md" then
    return nil
  end
  return base:gsub("%.md$", "")
end

--- Permanent title (R-frontmatter): the renamed transcript's basename wins
--- over the generated description.
function M.identity(path, description)
  return M.file_title(path) or (description and description ~= "" and description) or nil
end

--- The live frontmatter description for a session buffer.
function M.description(buf)
  local e = frontmatter.end_line(buf)
  if not e then
    return nil
  end
  local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false))
  return fm and fm.description or nil
end

--- "agent · <identity>" for a subagent row. The identity is the first
--- non-empty of the filename title, description, task, fallback and
--- fallback_label, so the live label and the saved history list build the
--- same chain.
function M.agent_label(agent, title, description, task, fallback, fallback_label)
  local identity = (title and title ~= "" and title)
    or (description and description ~= "" and description)
    or (task and task ~= "" and task)
    or (fallback and fallback ~= "" and fallback)
    or fallback_label
    or ""
  return agent .. " · " .. identity
end

--- Shared picker identity: renamed filename, description, then directory.
--- Project overviews prefix the cwd so sessions from different worktrees are
--- obvious.
function M.label(path, description, project_cwd)
  local identity = M.identity(path, description)
  if not identity then
    identity = (path and path ~= "" and paths.session_name(path)) or "session"
  end
  return project_cwd and project_cwd ~= "" and (project_cwd .. "  " .. identity) or identity
end

--- Currently-loaded session paths. A loaded blank session should be visible
--- before its first prompt, and any loaded session is listed while its buffer
--- pins it — including one opened directly from another project's folder.
local function open_session_paths()
  local loaded = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.b[b].yap then
      local path = vim.b[b].yap_path or vim.api.nvim_buf_get_name(b)
      if path ~= "" then
        loaded[vim.fs.normalize(path)] = b
      end
    end
  end
  return loaded
end

--- UTC "YYYY-MM-DDTHH:MM:SSZ" (the frontmatter timestamp format) → epoch
--- seconds, or nil when unparseable. Pure civil-date arithmetic (Howard
--- Hinnant's days_from_civil), so it is immune to timezone and DST — the
--- picker sorts and ages sessions by this value, falling back to file mtime
--- only when both stamps are unparseable.
local function utc_epoch(s)
  if not s or s == "" then
    return nil
  end
  local y, mo, d, h, mi, se = s:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z?$")
  if not y then
    return nil
  end
  y, mo, d, h, mi, se = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(se)
  local yy = y - ((mo <= 2) and 1 or 0)
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * (mo + ((mo > 2) and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + h * 3600 + mi * 60 + se
end

function M.activity_time(fm, path)
  return utc_epoch(fm and fm.updated_at) or utc_epoch(fm and fm.created_at) or vim.fn.getftime(path)
end

--- List saved sessions (scope "cwd"|"all": R-session-is-file). Items:
--- { path, activity, text, model, previous?, icon? }.
function M.list(scope)
  -- Candidate transcripts: { path, project }, where `project` prefixes the
  -- label only in the "all" scope so sessions from different worktrees are
  -- distinguishable.
  local transcripts, seen = {}, {}
  local loaded = open_session_paths()
  local function add(path, project)
    path = vim.fs.normalize(path)
    if path ~= "" and not seen[path] and vim.fn.filereadable(path) == 1 then
      seen[path] = true
      transcripts[#transcripts + 1] = { path = path, project = project }
    end
  end

  if scope == "all" then
    for name, type in vim.fs.dir(paths.sessions_root()) do
      if type == "directory" then
        local dir = vim.fs.joinpath(paths.sessions_root(), name)
        for _, sdir in ipairs(paths.session_dirs(dir)) do
          add(paths.transcript_in(sdir), paths.slug_cwd(dir))
        end
      end
    end
  else
    for _, sdir in ipairs(paths.session_dirs(paths.session_dir(vim.fn.getcwd()))) do
      add(paths.transcript_in(sdir))
    end
  end
  -- Any currently-loaded session is listed while its buffer pins it: a
  -- portable transcript, or a session opened directly from another project's
  -- folder, has no discoverable location otherwise.
  for path in pairs(loaded) do
    add(path)
  end

  local items = {}
  for _, entry in ipairs(transcripts) do
    -- Each candidate is already a resolved transcript path; the frontmatter
    -- supplies its description, model and fork/subagent link.
    local path = entry.path
    local loaded_buf = loaded[path]
    local lines, full
    if loaded_buf then
      lines = vim.api.nvim_buf_get_lines(loaded_buf, 0, -1, false)
      full = true
    else
      lines = vim.fn.readfile(path, "", 200)
      full = false
    end
    local fm = frontmatter.parse(lines)
    local description = fm and fm.description or ""
    local item = {
      path = path,
      activity = M.activity_time(fm, path),
      text = M.label(path, description, entry.project),
      model = fm and fm.provider and fm.model and (fm.provider .. "/" .. fm.model) or nil,
      previous = fm and vim.tbl_count(fm.previous) > 1 and fm.previous or nil,
    }
    if fm and fm.kind == "eval" then
      -- One-shot evals are files, not entries in the conversation picker.
    elseif (fm and fm.subagent_parent) or (loaded_buf and vim.b[loaded_buf].yap_subagent_parent) then
      -- Delegated transcripts remain accessible through their parent's calls.
    elseif fm and fm.forked_from then
      item.icon = icons().fork
      items[#items + 1] = item
    elseif
      not empty_eval_scaffold(fm, description, path, lines, full)
      and (
        description ~= ""
        or M.file_title(path) ~= nil
        or (fm and (fm.turns or 0) > 0)
        or has_pending_user_text(path, lines, full)
        or loaded[path]
      )
    then
      items[#items + 1] = item
    end
  end

  table.sort(items, function(a, b)
    if a.activity == b.activity then
      return a.path < b.path
    end
    return a.activity > b.activity
  end)
  return items
end

local function preview_item(item)
  return M.preview(vim.fn.readfile(item.path))
end

--- Relative "how long ago" from a last-activity epoch (see utc_epoch):
--- "2d ago", "3h5m ago", "42m ago", "10s ago". Empty when the time is
--- missing or in the future. The picker sorts by the same value, so the age
--- reads in the recency order the rows are already in.
local function rel_age(epoch)
  if not epoch or epoch <= 0 then
    return ""
  end
  local diff = os.difftime(os.time(), epoch)
  if diff < 0 then
    return ""
  end
  return util.since(diff) .. " ago"
end

M.relative_age = rel_age

--- Pick a session; on_choice(path) is called with the selected file.
function M.pick(opts, on_choice)
  opts = opts or {}
  local scope = opts.scope or "cwd"
  local items = M.list(scope)
  if #items == 0 then
    vim.notify("yap: no saved conversations in this scope", vim.log.levels.INFO)
    return
  end
  local scope_label = scope == "all" and "all projects" or "cwd project"
  local projects = {}
  for _, item in ipairs(items) do
    projects[paths.project_cwd(item.path)] = true
  end
  local multiple_projects = scope == "all" and vim.tbl_count(projects) > 1
  local labels, width = {}, 0
  for _, item in ipairs(items) do
    local project = paths.project_cwd(item.path)
    local label = item.text
    if scope == "all" and vim.startswith(label, project .. "  ") then
      label = label:sub(#project + 3)
    end
    if item.icon then
      label = item.icon .. " " .. label
    end
    local age = rel_age(item.activity)
    if age ~= "" then
      label = label .. "  (" .. age .. ")"
    end
    labels[item] = label
    width = math.max(width, vim.fn.strdisplaywidth(label))
  end
  vim.ui.select(items, {
    prompt = "Pick yap session (" .. scope_label .. ")",
    kind = "yap_session",
    format_item = function(item)
      local label = labels[item]
      if multiple_projects then
        label = label .. string.rep(" ", width - vim.fn.strdisplaywidth(label) + 2) .. paths.project_cwd(item.path)
      end
      return label
    end,
    preview_item = preview_item,
  }, function(choice)
    if choice then
      on_choice(choice.path)
    end
  end)
end

--- The path a session's display name derives from: the buffer name when it is
--- a real file path (so a `:file` rename is reflected immediately), else the
--- recorded session path (for scheme-named scratch buffers).
function M.display_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name ~= "" and not name:match("^%a+://") then
    return name
  end
  return vim.b[buf].yap_path or name
end

--- Session label for the picker and notifications: the renamed filename,
--- else the generated `description`, else the directory name. Subagents nest
--- under their parent when it is open.
function M.live_label(buf, parent)
  local path = M.display_path(buf)
  local e = frontmatter.end_line(buf)
  local fm = e and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false)) or nil
  local label = M.label(path, fm and fm.description)
  local role = picker.agent(fm, buf)
  if role then
    local task = M.task(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    local fallback = view.collapse(vim.b[buf].yap_subagent_task or "")
    label = M.agent_label(role, M.file_title(path), fm and fm.description, task, fallback, label)
  end
  -- The type glyph (fork/agent icon) is added by the pickers; here the label
  -- carries only the orphan hint when the parent is not open.
  local is_child = role ~= nil and ((fm and fm.subagent_parent) or vim.b[buf].yap_subagent_parent) ~= nil
  if is_child and not parent then
    return label .. " (parent not shown)"
  end
  return label
end

return M
