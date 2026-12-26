local M = {}

local state = require("harness.state")
local document = require("harness.model.document")
local event = require("harness.model.event")
local audit = require("harness.client.audit")
local drawer = require("harness.ui.drawer")
local costguard = require("harness.client.costguard")
local guard = require("harness.ui.guard")
local scratchmod = require("harness.client.scratch")
local subagent = require("harness.client.subagent")
local toolslots = require("harness.client.toolslots")
local describe = require("harness.client.describe")
local spinner = require("harness.ui.spinner")
local context = require("harness.model.context")
local frontmatter = require("harness.model.frontmatter")
local config = require("harness.config")
local paths = require("harness.path")
local session = require("harness.session")
local system = require("harness.client.system")
local maintain = require("harness.session.maintain")
local lsp = require("harness.client.lsp")
local util = require("harness.util")

-- Per-buffer state aliases (kept in harness.state so winbar/picker/setup
-- reach the same tables).
local running = state.running
local stopped = state.stopped
local live = state.live
local errors = state.errors
local last_turn = state.last_turn
local awaiting = state.awaiting
local steer = state.steer
local model_switch = state.model_switch
local servers = state.servers
local subagent_children = state.subagent_children
local subagent_done = state.subagent_done
local pending_approvals = state.pending_approvals
local preflight, confirmations = {}, {}
local turn_start_ns = vim.api.nvim_create_namespace("yap_turn_start")

-- A hard stop within this window discards the partial (R-error-surface).
local STOP_DISCARD_MS = 10000

--- Place the cursor where the user resumes after a cancelled turn: on the
--- fresh prompt's input line when the partial was kept, or on the restored
--- original message when the attempt was discarded (the stop marker below it
--- is a record, not an input line).
local function focus_stopped_prompt(turn)
  local buf, win = turn.buf, turn.stop_win
  if
    not win
    or not vim.api.nvim_win_is_valid(win)
    or vim.api.nvim_get_current_win() ~= win
    or vim.api.nvim_win_get_buf(win) ~= buf
  then
    return
  end
  local row = turn.restored_line or vim.api.nvim_buf_line_count(buf)
  local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
  local col = line == "" and 0 or math.max(0, #line - 1)
  vim.api.nvim_win_set_cursor(win, { row, col })
  -- Cancellation completes asynchronously. Don't pull the user back if they
  -- navigated away before entering insert mode.
  vim.schedule(function()
    if
      vim.api.nvim_win_is_valid(win)
      and vim.api.nvim_get_current_win() == win
      and vim.api.nvim_win_get_buf(win) == buf
      and not running[buf]
      and vim.deep_equal(vim.api.nvim_win_get_cursor(win), { row, col })
    then
      vim.cmd(line == "" and "startinsert" or "startinsert!")
    end
  end)
end

-- The live (user-merged) config table and the facade commands are reached
-- through the harness facade so this module never loads init at import time.
local function harness()
  return require("harness")
end

--- Record a finished turn's reading at the end of the answer it produced: the
--- fill of the model's context window, the model and the turn's cost. The
--- winbar shows these only for the latest turn, so the transcript would
--- otherwise lose them; the marker is display-only (never sent to the
--- provider) and keys to the `# @assistant` heading above it, where the sign
--- column reads the fill and the fold summary reads all three. A turn with no
--- window, no price and no model has nothing to record.
local function append_turn_reading(buf, ev)
  local fields = { model = type(ev.model) == "string" and ev.model ~= "" and ev.model or nil }
  local window, prompt = tonumber(ev.context_window), tonumber(ev.context_prompt)
  if window and window > 0 and prompt and prompt > 0 then
    fields.context_prompt = prompt
    fields.context_window = window
  end
  local cost = tonumber(ev.cost)
  if cost and cost > 0 then
    fields.cost = cost
  end
  if not fields.context_window and not fields.cost and not fields.model then
    return
  end
  document.append_lines(buf, { event.line("turn_reading", nil, fields) })
end

-- Honor a close_session request by wiping the buffer. The turn has already
-- been saved by whichever completion path reached this point.
local function close_if_requested(turn)
  local buf = turn.buf
  if turn.close_requested and not running[buf] and vim.api.nvim_buf_is_valid(buf) then
    -- Close the session's panels first. Wiping the session buffer would
    -- otherwise leave an open notes/tail drawer as the surviving window, so
    -- "close the session" lands the user in their scratch notes instead of on
    -- a normal buffer. Only the drawer windows close: the notes draft and the
    -- tail state survive in their buffers.
    local scratch = vim.b[buf].yap_scratch
    if scratch and vim.api.nvim_buf_is_valid(scratch) then
      drawer.close(scratch, buf)
    end
    local t = audit.view(buf)
    if t and vim.api.nvim_buf_is_valid(t.bufnr) then
      drawer.close(t.bufnr, buf)
    end
    vim.api.nvim_buf_delete(buf, { force = true })
    -- Neovim reports success but keeps the sole buffer alive. Give any
    -- remaining windows an ordinary replacement, then wipe the session.
    if vim.api.nvim_buf_is_valid(buf) then
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        vim.api.nvim_set_option_value("winfixbuf", false, { win = win, scope = "local" })
        vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
      end
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
end
local function answer_approval(buf, approved, auto)
  local ev = pending_approvals[buf]
  if not ev then
    return
  end
  pending_approvals[buf] = nil
  -- No live backend means the call can no longer be answered; never approve
  -- a stale call.
  local process = servers[buf]
  if process then
    -- Toggling auto-accept also sweeps already parked requests through here.
    if auto == nil then
      auto = state.auto_accept[buf]
    end
    local ts = event.now()
    process:write(vim.json.encode({
      type = "approval_result",
      id = ev.id,
      approved = approved,
      auto = auto or false,
      ts = ts,
    }) .. "\n")
    audit.append_event(
      buf,
      { type = "approval_result", id = ev.id, approved = approved, ts = os.date("%Y-%m-%dT%H:%M:%S") }
    )
    guard.record_result(buf, ev, approved, auto)
  end
  -- Re-render after the result is written (and pending cleared) so an
  -- answered approval leaves the board instead of staying parked.
  guard.touch(buf)
end
M.answer_approval = answer_approval

-- Approval is a non-blocking notification, not a modal: the turn is parked
-- (the backend waits up to five minutes) and the user answers deliberately
-- via guard(). ERROR level plus the shield icon make an action-required
-- pause unmistakable.
local function notify_approval(buf, ev)
  vim.notify(
    ("yap: %s needs approval — %s: %s"):format(session.live_label(buf), ev.tool or "tool", ev.reason or "review call"),
    vim.log.levels.ERROR,
    { title = "yap approval required", icon = harness().config.icons.approval }
  )
end

-- A guard rule matched: the turn is parked and the user answers via the
-- guard board (Run/Deny) or auto-accept. This is a top-level
-- approval_request frame (not a nested event) because it demands a reply.
local function handle_approval_request(buf, ev)
  ev.ts = os.date("%Y-%m-%dT%H:%M:%S")
  audit.append_event(buf, ev)
  pending_approvals[buf] = ev
  local auto = state.auto_accept[buf]
  if not auto then
    local parent = vim.b[buf] and vim.b[buf].yap_subagent_parent
    if parent and vim.api.nvim_buf_is_valid(parent) then
      auto = state.auto_accept[parent]
    end
  end
  if auto then
    answer_approval(buf, true, true)
  else
    notify_approval(buf, ev)
    guard.touch(buf)
  end
end

-- Forward condensed child activity to the parent. Three independent effects:
-- the parent's live tail mirrors streamed child output, the parent winbar
-- shows the child's current phase, and a throttled liveness signal to the
-- parent's serve process keeps its subagent tool's inactivity deadline
-- honest. The parent model's context is untouched: progress is UI and
-- liveness only, never appended to the message history.
local function relay_subagent(buf, status, detail, delta)
  local parent = vim.b[buf] and vim.b[buf].yap_subagent_parent
  local id = vim.b[buf] and vim.b[buf].yap_subagent_id
  if not parent or not id or not vim.api.nvim_buf_is_valid(parent) then
    return
  end
  local since_map = state.subagent_since[parent] or {}
  state.subagent_since[parent] = since_map
  local phase_map = state.subagent_phase[parent] or {}
  state.subagent_phase[parent] = phase_map
  local signal_map = state.subagent_last_signal[parent] or {}
  state.subagent_last_signal[parent] = signal_map
  -- 1. Tail mirror (unthrottled: every byte of child output).
  if delta and delta ~= "" then
    audit.append_tail(parent, id, delta)
  end
  local now = vim.uv.now()
  -- 2. Winbar phase (throttled for per-token text; skipped for output bytes,
  --    which carry no phase change).
  if status ~= "output" and not (status == "text" and now - (signal_map[id] or 0) < 1000) then
    local key = status .. "|" .. (detail or "")
    if phase_map[id] ~= key then
      phase_map[id] = key
      since_map[id] = now
    end
    local since = since_map[id] or now
    local label
    if status == "approval" then
      label = "subagent · awaiting approval"
    elseif status == "text" then
      label = "subagent · answering"
    elseif detail then
      label = "subagent · " .. detail
    else
      label = "subagent · working"
    end
    live[parent] = { name = label, ms = now - since }
    util.redraw_status()
  end
  -- 3. Liveness signal to the parent's serve process (throttled to 1s; an
  --    approval wait is signalled immediately so the clock suspends).
  if status ~= "approval" and now - (signal_map[id] or 0) < 1000 then
    return
  end
  signal_map[id] = now
  local process = servers[parent]
  if process then
    process:write(vim.json.encode({ type = "subagent_progress", id = id, status = status }) .. "\n")
  end
end

local function handle_event(buf, ev)
  if type(ev) ~= "table" then
    return
  end
  ev.ts = os.date("%Y-%m-%dT%H:%M:%S")
  if ev.type == "tool_start" and ev.log then
    local logs = state.live_logs[buf] or {}
    state.live_logs[buf] = logs
    logs[ev.log] = { name = ev.name or "tool", log = ev.log, since = os.time(), pending = "" }
    live[buf] = logs[ev.log]
    audit.tool_start(buf, ev.command or ev.name or "tool")
    relay_subagent(buf, "tool", ev.name or "tool")
  elseif ev.type == "tool_end" then
    audit.flush(buf, ev.log) -- emit any unterminated final line
    local logs = state.live_logs[buf] or {}
    logs[ev.log] = nil
    local _, next_log = next(logs)
    live[buf] = next_log
    -- The untruncated log is no longer needed once its bytes have streamed
    -- (a truncated log stays: its result references it).
    if ev.log and not ev.truncated then
      pcall(os.remove, ev.log)
    end
  elseif ev.type == "subagent_timeout" then
    local children = subagent_children[buf]
    local child = children and children[ev.id]
    if child then
      M.stop(child)
    end
  elseif ev.type == "approval_timeout" then
    local req = pending_approvals[buf]
    pending_approvals[buf] = nil
    audit.append_event(buf, ev)
    guard.record_result(buf, req, nil)
    guard.touch(buf)
  elseif ev.type == "tool_call" then
    if ev.id then
      local counts = state.tool_call_counts[buf] or {}
      counts[ev.id] = (counts[ev.id] or 0) + 1
      state.tool_call_counts[buf] = counts
      state.last_tool_call[buf] = { id = ev.id, occurrence = counts[ev.id] }
    end
    audit.append_event(buf, ev) -- full arguments for every tool (bash renders via tool_start)
  elseif ev.type == "tool_result" then
    audit.append_event(buf, ev) -- full result; bash output already streamed above
  elseif ev.type == "retry" then
    -- The adapter is about to retry a transient failure, so the pause before
    -- the first token is explained (winbar icon) instead of looking like a
    -- hang. The first token of the retried attempt clears it again (see
    -- handle_frame), as does a step that ends without emitting text.
    state.retrying[buf] = { attempt = ev.attempt, of = ev.of }
    audit.append_event(buf, ev)
  elseif ev.type == "steer" then
    if steer[buf] == ev.text then
      steer[buf] = nil -- delivered: remove only the matching live draft
      local scratch = vim.b[buf].yap_scratch
      if scratch and vim.api.nvim_buf_is_valid(scratch) and scratchmod.section_text(scratch, "steer") == ev.text then
        scratchmod.set_section(scratch, "steer", {})
      end
    end
    audit.append_event(buf, ev) -- audit trail: a steering message landed mid-turn
  elseif ev.type == "model_change" then
    model_switch[buf] = nil -- delivered (or failed): the pending-switch icon clears
    if not ev.error and ev.to then
      local last = vim.b[buf].yap_last_send or {}
      last.combo = ev.to
      vim.b[buf].yap_last_send = last
    end
    audit.append_event(buf, ev) -- audit trail: a model switch landed mid-turn
  elseif ev.type == "tool_text_warning" then
    audit.append_event(buf, ev) -- the model emitted a tool call as text; nothing ran
  elseif ev.type == "error" then
    audit.append_event(buf, ev) -- a turn failed: classified code + message
  elseif ev.type == "cache_request" or ev.type == "cache_response" or ev.type == "cache_stream" then
    audit.append_event(buf, ev)
  elseif ev.type == "usage" then
    -- One line per model step: the durable per-step prompt/cache split, so a
    -- tool-heavy turn's reuse can be attributed step by step instead of only
    -- as a turn average. Cumulative totals still come from turn_end
    -- (fold_usage counts turn_end alone), so this never double-counts.
    state.live_usage[buf] = ev
    state.retrying[buf] = nil -- the step finished: any retry pause is over
    audit.append_event(buf, ev)
    util.redraw_status()
  elseif ev.type == "turn_end" then
    state.live_usage[buf] = nil
    last_turn[buf] = ev -- for the User YapTurnDone event on exit
    -- The transcript keeps its own reading of the turn: written into the
    -- answer's block before the fresh prompt lands below it.
    append_turn_reading(buf, ev)
    -- The audit log is the single source of truth for usage: this folds the
    -- turn into both the since-open and all-time totals (see audit.lua).
    audit.apply_turn_end(buf, ev)
    -- A turn may have answered or expired approvals; re-render the board so
    -- it reflects the settled turn even if its own touch() raced the event.
    guard.touch(buf)
  end
end

-- Wire error code → short category the notify prefixes; the full message
-- still follows. Only programmatic consumers read state.error_code.
local ERROR_CATEGORY = {
  [-32001] = "authentication failed",
  [-32002] = "rate limited",
  [-32003] = "network error",
  [-32004] = "context window exceeded",
  [-32005] = "provider error",
  [-32006] = "out of credit",
  [-32602] = "invalid request",
  [-32700] = "malformed request",
}

--- Remove the incomplete assistant turn and return to the prompt that
--- started it. The extmark follows edits above the streaming reply.
local function restore_prompt(buf, anchor)
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, turn_start_ns, anchor, {})
  vim.api.nvim_buf_del_extmark(buf, turn_start_ns, anchor)
  if #mark == 0 then
    return
  end
  local first = mark[1]
  if first > 0 and vim.api.nvim_buf_get_lines(buf, first - 1, first, false)[1] == "" then
    first = first - 1 -- remove the separator inserted before # @assistant
  end
  local fold = require("harness.ui.fold")
  fold.before_change(buf)
  vim.api.nvim_buf_set_lines(buf, first, -1, false, {})
  fold.after_append(buf)
  -- 1-based line of the restored prompt's last line, so a discarded turn can
  -- return the cursor to the original message for editing.
  return first
end

--- Whether nothing streamed after the turn-start heading: an empty
--- `# @assistant` block. An error with no partial reply falls back to
--- restoring the prompt instead of leaving a phantom assistant heading.
local function assistant_block_empty(buf, anchor)
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, turn_start_ns, anchor, {})
  if #mark == 0 then
    return true
  end
  local lines = vim.api.nvim_buf_get_lines(buf, mark[1] + 1, -1, false)
  for _, l in ipairs(lines) do
    if l:match("%S") then
      return false
    end
  end
  return true
end

--- Report an error and record it as a parse-excluded marker in the buffer.
--- `code` is the wire error code (nil for a backend exit, which is
--- classed as internal); it selects the notify category and is stored in
--- state.error_code for programmatic consumers. The marker is appended after
--- the failed reply (or in its place when nothing streamed); it is never
--- sent to the provider.
local function report_error(buf, err, code)
  errors[buf] = err
  state.error_code[buf] = code
  -- The marker is an HTML comment: neutralize any `-->` in the error
  -- text so it can't close the comment early for markdown renderers.
  local lines = { "<!-- yap:error" }
  vim.list_extend(lines, vim.split(err:gsub("%-%->", "-- >"), "\n", { plain = true }))
  table.insert(lines, "-->")
  document.append_lines(buf, lines)
  -- A delegated failure is returned to the running parent as a tool result;
  -- a direct follow-up in the child should still report its own error.
  local parent = vim.b[buf].yap_subagent_parent
  if not (parent and running[parent]) then
    local category = ERROR_CATEGORY[code]
    vim.notify("yap: " .. (category and (category .. " — ") or "") .. err, vim.log.levels.ERROR)
  end
end

--- Close dangling regions left by an interrupted stream. A cancelled
--- stop() (or a backend that died) can end mid-way through an open
--- region: a thinking comment (close with `-->`), a multi-line tool header
--- (an unterminated comment: `-->`, then the region closer), or a tool region
--- whose header landed but whose result didn't (`<!-- /yap:tool -->`). The
--- structural parse already knows which regions are still open — and, unlike a
--- raw line scan, is not fooled by a marker quoted inside a fence.
--- Idempotent; cheap enough to run on every turn exit.
local function repair_stream_tail(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local open = require("harness.model.structure").open_tail(buf)
  local repair = {}
  if open.comment then
    table.insert(repair, "-->")
  end
  if open.tool then
    table.insert(repair, "<!-- /yap:tool -->")
  end
  if #repair > 0 then
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, repair)
  end
end

-- An undelivered steer becomes a user draft so it cannot silently disappear.
local function leave_undelivered_steer(turn)
  local buf = turn.buf
  local text = steer[buf]
  steer[buf] = nil
  if not text then
    return
  end
  local scratch = vim.b[buf].yap_scratch
  -- A late user instruction outranks an agent's close_session request.
  turn.close_requested = nil
  if scratch and vim.api.nvim_buf_is_valid(scratch) then
    vim.notify("yap: steer was not delivered; draft remains in scratch (send again with <C-s>)", vim.log.levels.WARN)
  else
    document.append_message(buf, "user", vim.split(text, "\n", { plain = true }))
    session.save(buf)
    vim.notify("yap: steer was not delivered; draft is in the user prompt (send with <C-s>)", vim.log.levels.WARN)
  end
end

--- Terminal dispositions (awaiting/stopped/errors): mutually exclusive and
--- persistent until the next send. A hard kill within STOP_DISCARD_MS of the
--- send discards the partial; any other stop or failure keeps it.
local function close_stream(turn, outcome, err, code)
  local buf, anchor = turn.buf, turn.anchor
  awaiting[buf] = nil
  stopped[buf] = nil
  if outcome == "ok" then
    vim.api.nvim_buf_del_extmark(buf, turn_start_ns, anchor)
    document.append_lines(buf, { "# @user", "" })
    awaiting[buf] = true
  elseif outcome == "stopped" or outcome == "killed" then
    local force = outcome == "killed"
    vim.api.nvim_buf_del_extmark(buf, turn_start_ns, anchor)
    document.append_lines(buf, {
      event.line(
        "turn_stopped",
        force and "Turn force-stopped" or "Turn stopped",
        { outcome = force and "killed" or "stopped" }
      ),
      "",
      "# @user",
      "",
    })
    stopped[buf] = true
  elseif outcome == "discarded" then
    turn.restored_line = restore_prompt(buf, anchor)
    stopped[buf] = true
    document.append_lines(buf, { event.line("turn_stopped", "Turn cancelled", { outcome = "discarded" }) })
  else -- "error"
    if assistant_block_empty(buf, anchor) then
      restore_prompt(buf, anchor)
    else
      vim.api.nvim_buf_del_extmark(buf, turn_start_ns, anchor)
    end
    report_error(buf, err, code)
    document.append_lines(buf, { "# @user", "" })
  end
  model_switch[buf] = nil
  if outcome ~= "ok" then
    state.clear_queued[buf] = nil
    state.compact_queued[buf] = nil
  end
  document.ensure_prompt_blank(buf)
  session.touch(buf)
  session.save(buf)
  leave_undelivered_steer(turn)
  if subagent_done[buf] then
    local done = subagent_done[buf]
    subagent_done[buf] = nil
    done(outcome == "ok")
  end
end
local function sync_followers(turn)
  document.sync_followers(turn.buf, turn.followers, turn.expected_follow, turn.paused_follow)
end

local function follow_tail(turn)
  document.follow_windows(turn.buf, turn.followers, turn.expected_follow)
end

local function flush_pending(turn, final)
  if turn.pending == "" then
    return
  end
  local data = turn.pending
  turn.pending = ""
  if not final then
    data, turn.pending = document.split_stream_tail(turn.buf, data)
  end
  if data ~= "" then
    sync_followers(turn)
    document.append_text(turn.buf, data)
    follow_tail(turn)
  end
end

local function stop_flush(turn)
  if turn.flush_timer then
    turn.flush_timer:stop()
    turn.flush_timer:close()
    turn.flush_timer = nil
  end
end

-- Batch tokens without postponing the flush on each arrival. Only a partial
-- structural prefix waits for the next batch (or the terminal frame).
local function append(turn, data)
  if data == "" then
    return
  end
  turn.pending = turn.pending .. data
  if not turn.flush_timer then
    turn.flush_timer = vim.uv.new_timer()
    turn.flush_timer:start(
      30,
      0,
      vim.schedule_wrap(function()
        if running[turn.buf] == turn then
          stop_flush(turn)
          flush_pending(turn)
        end
      end)
    )
  end
end

--- Whether the stop was requested within STOP_DISCARD_MS of the send. The
--- moment that counts is the first <C-c> (the user's decision to cancel), not
--- when the backend finally exits; the second press only ends the wait.
--- Unloading the buffer is not a cancellation: that stop keeps whatever
--- streamed.
local function cancelled_early(turn)
  return turn.started_at ~= nil
    and turn.stop_requested_at ~= nil
    and not turn.leaving
    and turn.stop_requested_at - turn.started_at < STOP_DISCARD_MS
end

local function disposition(turn, result)
  if result.cancelled then
    -- A single <C-c> is a graceful stop: it lets the current model step and
    -- its tool calls finish precisely so that work is kept, however early it
    -- lands. Only the second <C-c> (a hard kill) abandons the attempt, and
    -- then only while the turn is still young enough that the partial is not
    -- worth keeping.
    if not result.graceful and cancelled_early(turn) then
      return "discarded"
    end
    -- Otherwise the partial is work worth keeping; the stop only ends the
    -- turn. A killed backend is recorded apart from a graceful unwind.
    return result.graceful and "stopped" or "killed"
  end
  if not result.ok then
    local err = result.error
    if type(err) == "table" then
      return "error", err.message or result.stderr or "backend exited", err.code
    end
    return "error", err or result.stderr or "backend exited"
  end
  local buf = turn.buf
  local p = require("harness.model.structure").parse(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local anchor_line = vim.api.nvim_buf_get_extmark_by_id(buf, turn_start_ns, turn.anchor, {})[1] or #lines
  local embedded_error
  for _, r in ipairs(p.regions) do
    if r.kind == "error" and r.start > anchor_line then
      embedded_error = lines[r.start + 1]
    end
  end
  if embedded_error then
    return "error", embedded_error
  end
  return "ok"
end

local function complete(turn, result)
  local buf = turn.buf
  if running[buf] ~= turn then
    return
  end
  stop_flush(turn)
  flush_pending(turn, true)
  sync_followers(turn)
  toolslots.finish(turn, result.cancelled)
  running[buf] = nil
  state.retrying[buf] = nil
  spinner.cancel(buf)
  lsp.notify_streaming(buf, false)
  scratchmod.refresh(vim.b[buf].yap_scratch)
  local compact = vim.b[buf].yap_compact_pending
  vim.b[buf].yap_compact_pending = nil
  audit.flush(buf) -- emit any unterminated final line
  for path in pairs(state.live_logs[buf] or {}) do
    pcall(os.remove, path)
  end
  state.live_logs[buf] = nil
  live[buf] = nil
  spinner.stop_if_idle()
  repair_stream_tail(buf)

  local outcome, err, code = disposition(turn, result)
  if outcome ~= "ok" then
    if pending_approvals[buf] then
      pending_approvals[buf] = nil
      guard.touch(buf)
    end
    scratchmod.finish_queue(buf, false)
  end
  close_stream(turn, outcome, err, code)
  follow_tail(turn)
  if outcome ~= "ok" then
    if result.cancelled then
      focus_stopped_prompt(turn)
    end
    return
  end

  local queued_clear = state.clear_queued[buf]
  if queued_clear ~= nil then
    state.clear_queued[buf] = nil
    maintain.clear(buf, queued_clear)
    session.save(buf)
  end
  describe.refresh(buf, "answer")
  -- Bound the request for the next send: when the conversation outgrows the
  -- budget, clear old tool-result bodies in the background (no model call).
  require("harness.client.autoclear").after_turn(buf)
  -- Emit after the fresh user prompt and any queued clear are saved.
  vim.api.nvim_exec_autocmds("User", {
    pattern = "YapTurnDone",
    modeline = false,
    data = { buf = buf, turn = last_turn[buf], close_requested = turn.close_requested },
  })
  if compact then
    maintain.offer(buf)
  end
  close_if_requested(turn)
  scratchmod.finish_queue(buf, not errors[buf])
  if state.compact_queued[buf] ~= nil then
    -- Give an already queued follow-up first use of the pipe. If it starts a
    -- turn, keep compaction queued for that turn's completion.
    vim.schedule(function()
      if not vim.api.nvim_buf_is_loaded(buf) or running[buf] then
        return
      end
      local instructions = state.compact_queued[buf]
      state.compact_queued[buf] = nil
      if instructions == nil then
        return
      end
      local structure = require("harness.model.structure")
      local headings = structure.parse(buf).headings
      local prompt = headings[#headings]
      if prompt and prompt.role == "user" then
        local draft = table.concat(vim.api.nvim_buf_get_lines(buf, prompt.line, -1, false), "\n")
        if structure.strip_markers(draft):match("%S") then
          vim.notify("yap: queued compact cancelled to preserve the unsent draft", vim.log.levels.INFO)
          util.redraw_status()
          return
        end
      end
      maintain.compact_buf(buf, instructions)
    end)
  end
  util.redraw_status()
end

local function handle_frame(turn, frame, stderr)
  local buf = turn.buf
  if frame.type == "text" then
    -- The first token ends any retry pause: the icon means "waiting to try
    -- again", so it must not linger while the successful attempt streams.
    state.retrying[buf] = nil
    append(turn, frame.text or "")
    relay_subagent(buf, "text")
    return
  end
  sync_followers(turn)
  if frame.type == "tool_slot" then
    flush_pending(turn, true)
    toolslots.create(turn, frame)
  elseif frame.type == "tool_slot_state" then
    toolslots.running(turn, frame.slot)
  elseif frame.type == "tool_slot_result" then
    toolslots.result(turn, frame.slot, frame.text)
  elseif frame.type == "event" then
    if frame.event and frame.event.type == "turn_end" then
      -- The reading marker is written into the finished reply, so any text
      -- the batcher still holds must land first.
      flush_pending(turn)
    end
    handle_event(buf, frame.event)
  elseif frame.type == "tool_output" then
    audit.tool_output(buf, frame.log, frame.delta)
    relay_subagent(buf, "output", nil, frame.delta)
  elseif frame.type == "progress" then
    -- Throughput for the running tool, shown by the closed tool fold's elapsed
    -- readout (and the beacon's slowed beat).
    local logs = state.live_logs[buf]
    local l = logs and logs[frame.log]
    if l then
      l.ms, l.bytes, l.lines = frame.ms, frame.bytes, frame.lines
    end
  elseif frame.type == "approval_request" then
    handle_approval_request(buf, frame)
    relay_subagent(buf, "approval", frame.tool or "tool")
  elseif frame.type == "subagent_request" then
    subagent.start(buf, frame)
  elseif frame.type == "close_session" then
    -- Defer to turn completion so the reply streams out and the session
    -- file is saved before the buffer is wiped (complete()).
    turn.close_requested = true
  elseif frame.type == "turn_complete" then
    complete(turn, {
      ok = frame.ok == true,
      cancelled = frame.cancelled == true,
      error = frame.error,
      stderr = stderr,
      graceful = true,
    })
    return
  end
  follow_tail(turn)
end

-- Pipe framing belongs to the backend. Frames and flush timers belong to
-- the currently active turn, which changes each time the pipe is reused.
local function start_server(buf)
  local partial, stderr_partial, stderr_chunks = "", "", {}
  local handle
  local ok, started = pcall(
    vim.system,
    { harness().config.bin, "serve" },
    {
      stdin = true,
      text = true,
      stdout = vim.schedule_wrap(function(_, data)
        if not data or servers[buf] ~= handle then
          return
        end
        partial = partial .. data
        while servers[buf] == handle do
          local i = partial:find("\n", 1, true)
          if not i then
            break
          end
          local line = partial:sub(1, i - 1)
          partial = partial:sub(i + 1)
          if line == "" then
            -- skip an empty frame line
          else
            local ok, frame = pcall(vim.json.decode, line)
            if ok and type(frame) == "table" and frame.type then
              local turn = running[buf]
              if turn then
                local stderr
                if frame.type == "turn_complete" then
                  stderr = table.concat(stderr_chunks, "\n"):gsub("%s+$", "")
                  stderr_chunks = {}
                end
                handle_frame(turn, frame, stderr ~= "" and stderr or nil)
              end
            else
              -- A non-frame line on stdout is unexpected (the agent emits
              -- only frames here); surface it as error text, never as buffer.
              table.insert(stderr_chunks, line)
            end
          end
        end
      end),
      stderr = vim.schedule_wrap(function(_, data)
        if not data or servers[buf] ~= handle then
          return
        end
        stderr_partial = stderr_partial .. data
        while true do
          local i = stderr_partial:find("\n", 1, true)
          if not i then
            break
          end
          local line = stderr_partial:sub(1, i - 1)
          stderr_partial = stderr_partial:sub(i + 1)
          table.insert(stderr_chunks, line)
        end
      end),
    },
    vim.schedule_wrap(function(result)
      if servers[buf] ~= handle then
        return
      end
      servers[buf] = nil
      -- Flush any unterminated stderr line into the error text.
      if stderr_partial ~= "" then
        table.insert(stderr_chunks, stderr_partial)
      end
      local turn = running[buf]
      if turn then
        local stderr = table.concat(stderr_chunks, "\n")
        complete(turn, {
          ok = false,
          cancelled = turn.stop_requested == true,
          error = stderr:match("%S") and stderr or ("exit " .. result.code),
          graceful = false,
        })
      end
    end)
  )
  if not ok then
    return nil, started
  end
  handle = started
  servers[buf] = handle
  return handle
end

-- Wiping the buffer abandons its turn; queued pipe/timer callbacks must
-- not flush text or finalize it after the buffer is gone.
function M.forget(buf)
  preflight[buf], confirmations[buf] = nil, nil
  local turn, process = running[buf], servers[buf]
  running[buf], servers[buf] = nil, nil
  if turn then
    stop_flush(turn)
  end
  if process then
    process:kill(15)
  end
end

local function send_markers(buf, combo, cwd, override, ts)
  local last = vim.b[buf].yap_last_send or {}
  local parts, summary = {}, {}
  if vim.b[buf].yap_resume_pending then
    parts.resumed = true
    summary[#summary + 1] = "session resumed"
  end
  if last.combo and last.combo ~= combo then
    parts.model = { from = last.combo, to = combo }
    summary[#summary + 1] = "model " .. last.combo .. " → " .. combo
  end
  if last.cwd and last.cwd ~= cwd then
    parts.cwd = { from = last.cwd, to = cwd }
    summary[#summary + 1] = "cwd " .. last.cwd .. " → " .. cwd
  end
  if override and override.combo == combo then
    parts.cost = { combo = combo, estimate_usd = override.cost }
    summary[#summary + 1] = ("cost override $%.2f"):format(override.cost)
  end
  if #summary == 0 then
    return {}
  end
  return { event.prelude(parts, ts, table.concat(summary, "; ")), "" }
end

local function send(buf, override, resume, token)
  local function current()
    return preflight[buf] == token and vim.api.nvim_buf_is_loaded(buf)
  end
  -- A missing binary is not a startup error: surface it once, actionably,
  -- the first time a managed session starts a turn (LSP attach warns too),
  -- and re-check every send so a binary installed later is picked up.
  if not lsp.bin_available() then
    lsp.warn_missing_bin()
    return false
  end
  -- Import standalone photo paths before parsing or starting the turn. The
  -- resulting reference is visible in the buffer and survives later sends.
  local imported, attach_err = require("harness.client.attachment").import_paths(buf)
  if not current() then
    return false
  end
  if not imported then
    vim.notify("yap: " .. attach_err, vim.log.levels.WARN)
    return false
  end
  -- Child tool permissions are chosen by the caller. A hand-edited child
  -- frontmatter with an empty/missing list must never become unrestricted.
  local fm_end = frontmatter.end_line(buf)
  local fm = fm_end and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, fm_end, false))
  if fm and fm.subagent_parent and (not fm.tools or #fm.tools == 0) then
    vim.notify("yap: subagent has no permitted tools; set tools in frontmatter", vim.log.levels.WARN)
    return false
  end
  -- Ask the backend what this send would contain: the empty-send guard and
  -- session titling both need real messages, and the transcript → request
  -- conversion is Go-owned (R-single-reader). One query, two consumers.
  -- nil means no document server is attached, so the backend validates the
  -- request itself and titling is skipped.
  local messages = document.messages(buf)
  if not current() then
    return false
  end
  if messages and #messages == 0 then
    vim.notify("yap: no message to send; write under # @user", vim.log.levels.WARN)
    return
  end

  -- Label the session from the latest user message before transient context
  -- is appended, so the title model never sees a context tail.
  describe.refresh(buf, "user", messages or {})

  -- Transient context is appended to the trailing user message by the
  -- backend (R-request-context-tail), not here.
  local extra = context.snapshot()
  if not current() then
    return false
  end
  -- The harness's own boilerplate is a stable system prefix, kept first so
  -- it never perturbs the prompt cache.
  local system_prompt = system.about(buf)
  if not current() then
    return false
  end

  -- A refused pre-flight send has not started a turn: keep the previous
  -- disposition until the cost guard has actually authorized this one.
  -- provider/model come from the buffer vars (set by new() /
  -- change_model()), falling back to config; sync them so the winbar
  -- and this send agree.
  local provider, model = config.current_combo(buf)
  vim.b[buf].yap_provider = provider
  vim.b[buf].yap_model = model
  state.live_usage[buf] = nil

  -- The cost guard runs before anything is written or spawned, so a turn that
  -- would cost more than the configured threshold asks first and spends
  -- nothing when the answer is no. Every send route funnels through here; a
  -- subagent is never blocked because it has nobody to answer (R-cost-guard).
  local combo = provider .. "/" .. model
  confirmations[buf] = token
  local allowed = costguard.check(buf, combo, messages, fm ~= nil and fm.subagent_parent ~= nil, function(approved)
    -- Even an inline UI answer must wait for the caller's scratch rollback.
    token.resume = function()
      if confirmations[buf] ~= token then
        return
      end
      confirmations[buf] = nil
      if not approved or not vim.api.nvim_buf_is_loaded(buf) or running[buf] then
        return
      end
      local p, m = config.current_combo(buf)
      if p .. "/" .. m ~= combo then
        return
      end
      if resume then
        resume(approved)
      else
        M.send(buf, approved)
      end
    end
    if token.finished then
      vim.schedule(token.resume)
    end
  end)
  if not current() then
    return false
  end
  if not allowed then
    return false
  end
  confirmations[buf] = nil
  errors[buf] = nil
  state.error_code[buf] = nil
  stopped[buf] = nil
  awaiting[buf] = nil
  model_switch[buf] = nil

  -- A window already watching the end keeps watching it while the reply
  -- streams (follow_windows); one parked elsewhere is not dragged along.
  local turn = {
    buf = buf,
    followers = document.following_windows(buf),
    expected_follow = {},
    paused_follow = {},
    pending = "",
    started_at = vim.uv.now(),
  }
  -- New assistant output adopts the current view: in view 1 it stays
  -- folded; in views 2/3 it is visible as it arrives.
  document.append_lines(buf, { "# @assistant", "" })
  turn.anchor =
    vim.api.nvim_buf_set_extmark(buf, turn_start_ns, vim.api.nvim_buf_line_count(buf) - 2, 0, { right_gravity = false })
  running[buf] = turn
  follow_tail(turn)
  -- Sends never touch existing fold state or rewrite existing lines: the
  -- buffer is always in its final format, streaming only appends at the end,
  -- and new folds adopt the view's 'foldlevel' as they appear.
  spinner.start()

  local process = servers[buf]
  if not process then
    local err
    process, err = start_server(buf)
    if not process then
      complete(turn, { error = tostring(err) })
      return false
    end
  end
  turn.process = process
  spinner.begin(buf)
  lsp.notify_streaming(buf, true)
  scratchmod.refresh(vim.b[buf].yap_scratch)
  -- The frontmatter `tools` list is the per-session allowlist: hand-edit it
  -- (remove lines) to retract tools, effective on this send. A missing or
  -- empty list means unrestricted (all tools); a subagent child is refused
  -- earlier.
  local tools = fm and fm.tools and #fm.tools > 0 and fm.tools or nil
  local cwd, ts = vim.fn.getcwd(), event.now()
  local markers = send_markers(buf, combo, cwd, override, ts)
  local transcript = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local heading = #transcript - 1
  for i = #markers, 1, -1 do
    table.insert(transcript, heading, markers[i])
  end
  local payload = vim.json.encode({
    type = "turn",
    v = 1,
    provider = provider,
    model = model,
    -- The raw transcript, not flattened messages: the backend owns the
    -- send conversion (R-single-reader). System is the About Yap prefix;
    -- context is the transient tail appended to the trailing user
    -- message by the backend (R-request-context-tail).
    transcript = table.concat(transcript, "\n"),
    system = system_prompt,
    context = extra,
    tools = tools,
    -- Request-only (like the context tail): the backend's own cwd is fixed
    -- when the buffer spawns it, so the live cwd keeps the tools' documented
    -- "default: the Neovim cwd" true after a :cd.
    cwd = cwd,
    -- The session's assets/ folder: transient tool files (live-tail logs,
    -- inline scripts, header files) land here instead of /tmp.
    assets_dir = paths.assets_dir(buf),
    -- The session's cache folder: regenerable scratch (fetched downloads,
    -- inspection clones, build trees), outside the synced sessions tree.
    cache_dir = paths.cache_dir(buf),
    -- The sessions root: the `sessions` tool scopes its list/search/read to
    -- this, so the model can reach other saved sessions.
    sessions_dir = paths.sessions_root(),
    -- Resumes approval ids from the audit log across serve restarts.
    approval_seq = audit.max_approval_seq(buf),
  }) .. "\n"
  local ok, err = pcall(function()
    process:write(payload)
  end)
  if not ok then
    servers[buf] = nil
    pcall(process.kill, process, 15)
    complete(turn, { error = tostring(err) })
    return false
  end
  -- Insert the exact prelude sent above before any scheduled stream callback
  -- can run. It precedes the assistant anchor, so discarding a turn keeps the
  -- events.
  if #markers > 0 then
    local fold = require("harness.ui.fold")
    local mark = heading - 1
    fold.before_change(buf)
    vim.api.nvim_buf_set_lines(buf, mark, mark, false, markers)
    vim.api.nvim_buf_set_extmark(buf, turn_start_ns, mark + #markers, 0, { id = turn.anchor, right_gravity = false })
    fold.after_append(buf)
    follow_tail(turn)
  end
  vim.b[buf].yap_resume_pending = nil
  vim.b[buf].yap_last_send = { combo = combo, cwd = cwd }
  audit.append_event(buf, { type = "turn_start", combo = combo, cwd = cwd, ts = ts })
  return true
end

function M.send(buf, override, resume)
  buf = buf or vim.api.nvim_get_current_buf()
  if running[buf] or preflight[buf] then
    vim.notify("yap: turn already running; press <C-c> (or call stop()) to interrupt it", vim.log.levels.WARN)
    return false
  end
  if not vim.api.nvim_buf_is_loaded(buf) then
    return false
  end
  local token = {}
  preflight[buf], confirmations[buf] = token, nil
  local ok, result = pcall(send, buf, override, resume, token)
  if preflight[buf] == token then
    preflight[buf] = nil
  end
  if not ok then
    if confirmations[buf] == token then
      confirmations[buf] = nil
    end
    error(result, 0)
  end
  token.finished = true
  if token.resume then
    vim.schedule(token.resume)
  end
  return result
end

--- Cancel the in-flight turn for the current buffer (the backend survives).
function M.stop(buf, opts)
  buf = buf or vim.api.nvim_get_current_buf()
  preflight[buf], confirmations[buf] = nil, nil
  local turn = running[buf]
  if opts and opts.focus and turn then
    turn.stop_win = vim.api.nvim_get_current_win()
  end
  -- Closing the session is not a cancellation: the early-discard rule does
  -- not apply, so the saved transcript keeps whatever streamed.
  if opts and opts.leaving and turn then
    turn.leaving = true
  end
  local children = subagent_children[buf]
  if children then
    for _, child in pairs(children) do
      M.stop(child)
    end
  end
  state.compact_queued[buf] = nil
  scratchmod.finish_queue(buf, false) -- also retract a scheduled follow-up
  if opts and opts.leaving then
    -- Finish while BufUnload still gives us the transcript. A graceful cancel
    -- can otherwise stream into (or reload) the deleted buffer, and strand a
    -- parent waiting for this subagent's result.
    if turn then
      stopped[buf] = true
      complete(turn, { cancelled = true })
    end
    M.forget(buf)
    return
  end
  local proc = turn and turn.process
  if proc then
    if turn.stop_requested then
      -- The first stop asked the backend to unwind. Do not wait for a stuck
      -- tool or provider on the second press; the exit callback finishes the
      -- cancelled turn and the next send starts a fresh serve process.
      -- SIGTERM lets the backend kill tracked tool process groups before it
      -- exits; SIGKILL here would orphan a running bash command.
      proc:kill(15)
      vim.defer_fn(function()
        if servers[buf] == proc and running[buf] == turn then
          proc:kill(9) -- teardown itself is stuck; do not hold the session hostage
        end
      end, 500)
      return
    end
    turn.stop_requested = true
    turn.stop_requested_at = vim.uv.now()
    stopped[buf] = true
    -- Ask the backend to finish the current model step and its tool batch,
    -- then stop before starting another step. The turn context remains live,
    -- so an in-flight bash command can complete normally.
    local ok = pcall(function()
      proc:write(vim.json.encode({ type = "cancel" }) .. "\n")
    end)
    if not ok then
      -- Backend gone (killed externally): fall back to the old hard cleanup.
      servers[buf] = nil
      complete(turn, { cancelled = true })
    end
  end
end

return M
