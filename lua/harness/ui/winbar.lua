local M = {}

--- Set the self-evaluating yap winbar on `win` (default: current window).
--- Single home for the `%!v:lua.require'harness'.winbar()` expression; callers
--- decide when a window actually shows a session and needs the bar.
function M.apply(win)
  vim.api.nvim_set_option_value("winbar", "%!v:lua.require'harness'.winbar()", { win = win or 0, scope = "local" })
end

local state = require("harness.state")
local util = require("harness.util")
local config = require("harness.config")
local frontmatter = require("harness.model.frontmatter")
local spinner = require("harness.ui.spinner")
local view = require("harness.ui.view")
local picker = require("harness.ui.picker")
local session = require("harness.session")
local paths = require("harness.path")
local subagent = require("harness.ui.subagent")

local running = state.running
-- Last backend error per buffer; shown in the winbar until the next send.
local errors = state.errors
local stopped = state.stopped
-- Set when a turn completes (a `# @user` heading is appended) and cleared on
-- the next send; drives the "needs you" winbar state. A UI hint, not
-- conversation state (R-buffer-only-state) — same drift tradeoff as yap_usage.
local awaiting = state.awaiting
local steer = state.steer
local model_switch = state.model_switch
local retrying = state.retrying
local clear_queued = state.clear_queued
local sessions = state.sessions
local pending_approvals = state.pending_approvals
local subagent_children = state.subagent_children

-- Context is a percentage (`ctx 78%`), not a meter. The cache read-hit rate
-- earns a column only while it is unusually low.
local CACHE_WARN_PCT = 40

-- The winbar is a statusline: `%` starts a format item there, so any
-- literal `%` in segment text (a session title that contains a percent sign)
-- must be doubled. This runs on the content only — the `%#…#` / `%*`
-- highlight markers these helpers add are not escaped.
local function esc(text)
  return text:gsub("%%", "%%%%")
end

local function winbar_hl(text, group)
  return "%#Yap" .. group .. "#" .. esc(text) .. "%*"
end

-- Island segments share one raised background (`YapIsland`); each chip
-- keeps its own foreground via `YapIsland<Group>`. `%*` resets to the
-- WinBar default, so every island piece re-applies its own highlight.
local function island_hl(text, group, style)
  return "%#YapIsland" .. (style or "") .. (group or "") .. "#" .. esc(text) .. "%*"
end

-- A queued message: the session's scratch has an armed `# @queue`, sent when
-- the running turn ends. Reading the scratch flag keeps one source of truth
-- with the scratch's own "scheduled" label.
local function queued(buf)
  local scratch = vim.b[buf].yap_scratch
  if not (scratch and vim.api.nvim_buf_is_valid(scratch)) then
    return false
  end
  return vim.b[scratch].yap_queue_armed and true or false
end

--- True while any running subagent of `buf` has a parked approval. The guard
--- board lists the child's row, but the parent's own winbar must also flag the
--- decision it is blocked on: the parent's `pending_approvals` entry stays
--- empty while its subagent tool waits for the child's answer.
local function subagent_approval_pending(buf)
  local children = subagent_children[buf]
  if not children then
    return false
  end
  for _, child in pairs(children) do
    if vim.api.nvim_buf_is_valid(child) and pending_approvals[child] then
      return true
    end
  end
  return false
end

-- Open yap sessions (with subagents folded into their parent) classified
-- by state. Iterating a tiny module map, not a full buffer scan, keeps the
-- winbar cheap on every redraw; stale entries are skipped via the validity
-- check.
local function guard_visible(win)
  local guard = package.loaded["harness.ui.guard"]
  local tab = win and vim.api.nvim_win_get_tabpage(win) or vim.api.nvim_get_current_tabpage()
  return guard and guard.is_visible(tab)
end

local function session_counts()
  local counts = { running = 0, waiting = 0, stopped = 0, error = 0, idle = 0, approval = 0 }
  for b in pairs(sessions) do
    if
      vim.api.nvim_buf_is_valid(b)
      and vim.b[b].yap
      and not (vim.b[b].yap_subagent_parent or picker.agent(nil, b))
      and vim.b[b].yap_kind ~= "eval"
    then
      if pending_approvals[b] or subagent_approval_pending(b) then
        counts.approval = counts.approval + 1
      else
        local s = picker.state(b)
        if s == "running" then
          counts.running = counts.running + 1
        elseif s == "error" then
          counts.error = counts.error + 1
        elseif s == "stopped" then
          counts.stopped = counts.stopped + 1
        elseif s == "waiting" then
          counts.waiting = counts.waiting + 1
        else
          counts.idle = counts.idle + 1
        end
      end
    end
  end
  return counts
end

-- Seed the awaiting hint for a reopened session from its content (R-buffer-only-state):
-- it awaits the next reply when it has assistant history and ends on a
-- `# @user` heading. One-time scan at open, never on redraw.
function M.seed_awaiting(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local has_asst = false
  for _, l in ipairs(lines) do
    if l == "# @assistant" then
      has_asst = true
      break
    end
  end
  if not has_asst then
    awaiting[buf] = nil
    return
  end
  awaiting[buf] = nil
  for i = #lines, 1, -1 do
    if lines[i] == "# @user" then
      awaiting[buf] = true
      return
    elseif lines[i] == "# @assistant" then
      return
    end
  end
end

--- On reopen, restore the error signal only when its marker directly
--- precedes the trailing user prompt. Older error markers remain historical.
function M.seed_error(buf)
  local parsed = require("harness.model.structure").parse(buf)
  local last = parsed.headings[#parsed.headings]
  if not last or last.role ~= "user" then
    return
  end
  local previous = parsed.headings[#parsed.headings - 1]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = #parsed.regions, 1, -1 do
    local r = parsed.regions[i]
    if r.finish and r.finish < last.line then
      if r.kind == "error" and (not previous or r.start > previous.line) then
        local body = {}
        for j = r.start + 1, r.finish - 1 do
          body[#body + 1] = lines[j]
        end
        state.errors[buf] = table.concat(body, "\n")
      end
      return
    end
  end
end

--- The un-truncated generated `description`. Cached per changedtick;
--- re-reading and re-parsing frontmatter on every redraw is wasted work.
local title_cache = {} -- buf -> { tick, full }

local function full_description(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = title_cache[buf]
  if c and c.tick == tick then
    return c.full
  end
  local full
  local e = frontmatter.end_line(buf)
  if e then
    local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false))
    if fm and fm.description ~= "" then
      full = fm.description
    end
  end
  title_cache[buf] = { tick = tick, full = full }
  return full
end

--- Un-truncated title (R-frontmatter): renamed filename else description.
--- Read every call, so a `:file` rename shows up without a buffer change.
local function full_title(buf)
  return session.file_title(session.display_path(buf)) or full_description(buf)
end

--- The session's own id: the directory name that appears in its `:ls` path
--- (`23-004`, a named fork, or the project folder for a portable transcript).
--- Read off the path, never persisted, so it always matches the buffer name
--- and survives `:file` renames (which change only the filename).
local function session_id(buf)
  local name = paths.session_name(session.display_path(buf))
  if name and name ~= "" and name ~= "." and name ~= "/" then
    return name
  end
end

-- State and rollup on the left, session identity centered, readings on the right.
local function render_winbar(buf, win)
  win = win or vim.api.nvim_get_current_win()
  local _, model = config.current_combo(buf)
  local title = full_title(buf)
  local caller = subagent.caller(buf)
  local icons = require("harness").config.icons
  local inactive = win ~= vim.api.nvim_get_current_win()
  local ok_w, width = pcall(vim.api.nvim_win_get_width, win)
  if not ok_w or not width or width <= 0 then
    width = 999 -- no window context: render the full bar
  end
  -- The gutter is the line-number/sign/fold column band before the text; the
  -- state icon is centered in it, so the session content starts flush with
  -- the text. textoff is the live column count for the target window.
  local gutter = 0
  local ok_g, wins = pcall(vim.fn.getwininfo, win)
  if ok_g and wins and wins[1] then
    gutter = wins[1].textoff or 0
  end

  local function seg(text, group, island, cursive)
    return { text = text, group = group, island = island, cursive = cursive }
  end
  local function render_seg(s, upright)
    local text
    if s.group == "IslandCap" then
      local group = s.group .. (inactive and "NC" or "")
      text = winbar_hl(s.text, group)
    else
      local style = s.cursive and "Cursive" or (upright and s.group ~= "Sep" and "Upright" or nil)
      if s.island then
        text = island_hl(s.text, s.group, style)
      else
        text = winbar_hl(s.text, (style or "") .. (s.group or "Idle"))
      end
    end
    return text
  end
  local function width_of(segs)
    local n = 0
    for _, s in ipairs(segs) do
      n = n + vim.fn.strdisplaywidth(s.text)
    end
    return n
  end

  local rollup_counts = not inactive and not guard_visible(win) and session_counts() or nil
  local busy = running and running[buf]

  -- State stays visible; the rollup and id yield in crowded splits.
  local function left_segments(show_rollup, show_id)
    local left = {}
    local has_item = false
    local function add_item(item, sep)
      -- The first item sits flush at the text edge; later items get a
      -- separator: a two-column gap by default, or a middot where a running
      -- command hangs off the rollup. The gutter prefix is appended below.
      if has_item then
        left[#left + 1] = seg(sep or "  ", "Idle")
      end
      for _, s in ipairs(item) do
        left[#left + 1] = s
      end
      has_item = true
    end

    -- The buffer's own state is a one-cell icon centered in the gutter (the
    -- line-number, sign and fold columns). Session content — the
    -- rollup island and the description — starts flush at the text edge. The
    -- animated busy beacon only shows while the session is active; an
    -- inactive session drops it (a generating session needs no attention) but
    -- keeps its state icon, so a waiting/errored/stopped/idle session stays
    -- visible at a glance from another window.
    local state_icons = {}
    if busy and stopped[buf] then
      -- The first stop is still unwinding. Keep the spinner visible, but
      -- distinguish cancellation from ordinary generation (even if an
      -- approval was parked when the user pressed stop).
      if not inactive then
        state_icons[#state_icons + 1] = seg(icons.stopped, "Needs")
        local glyph = require("harness").config.nerd_font and spinner.glyph(buf) or spinner.plain_glyph(buf)
        state_icons[#state_icons + 1] = seg(glyph, "BusySpin")
      else
        state_icons[#state_icons + 1] = seg(icons.stopped, "Needs")
      end
    elseif pending_approvals[buf] or subagent_approval_pending(buf) then
      -- A parked approval outranks the busy spinner: the session needs a
      -- decision, not a "streaming" signal, and must stay visible from an
      -- inactive window too. A subagent's parked approval counts here as well
      -- (its own buffer carries the entry, but the parent is what is blocked).
      state_icons[#state_icons + 1] = seg(icons.approval, "Approval")
    elseif not inactive and busy then
      -- Pending actions (a queued message, clear, steer or model switch)
      -- appear immediately left of the running beacon. The queue and clear
      -- run at turn completion; the model switch and steer apply at the next
      -- boundary. The backoff icon marks a transient failure retry, not
      -- pending work.
      if queued(buf) or state.compact_queued[buf] ~= nil then
        state_icons[#state_icons + 1] = seg(icons.queue, "Needs")
      end
      if clear_queued[buf] then
        state_icons[#state_icons + 1] = seg(icons.clear, "Needs")
      end
      if steer[buf] then
        state_icons[#state_icons + 1] = seg(icons.steer, "Needs")
      end
      if model_switch[buf] then
        state_icons[#state_icons + 1] = seg(icons.model_switch, "Needs")
      end
      if retrying[buf] then
        state_icons[#state_icons + 1] = seg(icons.retry, "Needs")
      end
      local glyph = require("harness").config.nerd_font and spinner.glyph(buf) or spinner.plain_glyph(buf)
      state_icons[#state_icons + 1] = seg(glyph, "BusySpin")
    elseif inactive and busy then
      -- A generating session drops its animated beacon when inactive, but a
      -- static running glyph keeps the window from looking dead, and any
      -- queued message or maintenance, steer or model switch still
      -- advertises itself left of it.
      if queued(buf) or state.compact_queued[buf] ~= nil then
        state_icons[#state_icons + 1] = seg(icons.queue, "Needs")
      end
      if clear_queued[buf] then
        state_icons[#state_icons + 1] = seg(icons.clear, "Needs")
      end
      if steer[buf] then
        state_icons[#state_icons + 1] = seg(icons.steer, "Needs")
      end
      if model_switch[buf] then
        state_icons[#state_icons + 1] = seg(icons.model_switch, "Needs")
      end
      if retrying[buf] then
        state_icons[#state_icons + 1] = seg(icons.retry, "Needs")
      end
      state_icons[#state_icons + 1] = seg(icons.running, "Busy")
    elseif not busy then
      if errors[buf] then
        state_icons[#state_icons + 1] = seg(icons.error, "Error")
      elseif stopped[buf] then
        state_icons[#state_icons + 1] = seg(icons.stopped, "Needs")
      elseif queued(buf) or state.compact_queued[buf] ~= nil then
        state_icons[#state_icons + 1] = seg(icons.queue, "Needs")
      elseif steer[buf] then
        state_icons[#state_icons + 1] = seg(icons.steer, "Needs")
      elseif awaiting[buf] and picker.agent(nil, buf) then
        state_icons[#state_icons + 1] = seg(icons.done, "Idle")
      elseif awaiting[buf] then
        state_icons[#state_icons + 1] = seg(icons.waiting, "Needs")
      else
        state_icons[#state_icons + 1] = seg(icons.idle, "Idle")
      end
    end

    local icon_width = width_of(state_icons)
    if gutter > 0 and icon_width <= gutter then
      local lead = math.floor((gutter - icon_width) / 2)
      left[#left + 1] = seg(string.rep(" ", lead), "Idle")
      for _, s in ipairs(state_icons) do
        left[#left + 1] = s
      end
      local trail = gutter - lead - icon_width
      if trail > 0 then
        left[#left + 1] = seg(string.rep(" ", trail), "Idle")
      end
    elseif icon_width > 0 then
      -- No gutter (line numbers off), or the icon stack (pending actions plus
      -- the beacon) is wider than the gutter: the icons become the leftmost
      -- text item instead of overflowing the gutter and shifting the title.
      add_item(state_icons)
    end

    if caller then
      add_item({ seg("SUBAGENT", "Subagent") })
    end

    -- Session ids share the overview island.
    -- They outlive the rollup counts in the width ladder and keep the caps
    -- when the counts yield at a narrow width.
    local id = show_id and session_id(buf) or nil
    if caller and id then
      id = id:match("%-([a-z]+%d*)$") or id
    end
    local chips = {}
    if id then
      chips[#chips + 1] = { id, caller and "Subagent" or "Idle" }
    end

    -- The rollup totals open sessions by state, including this one. It is
    -- the active session's dashboard, so an inactive window hides it: a
    -- background session advertises only its own leftmost state icon and id.
    if show_rollup and rollup_counts then
      local counts = rollup_counts
      local order = {
        { icons.approval, counts.approval, "Approval" },
        { icons.running, counts.running, "Busy" },
        { icons.waiting, counts.waiting, "Needs" },
        { icons.stopped, counts.stopped, "Needs" },
        { icons.error, counts.error, "Error" },
        { icons.idle, counts.idle, "Idle" },
      }
      for _, chip in ipairs(order) do
        if chip[2] > 0 then
          chips[#chips + 1] = { chip[1] .. chip[2], chip[3] }
        end
      end
    end

    if #chips > 0 then
      -- The cap sits flush at the text edge; the usual one-cell inset inside
      -- it separates it from the first chip. The pill carries no leading
      -- whitespace.
      local island = {
        seg(icons.cap_l, "IslandCap"),
        seg(" ", nil, true),
      }
      for i, chip in ipairs(chips) do
        if i > 1 then
          island[#island + 1] = seg(" │ ", "Sep", true)
        end
        island[#island + 1] = seg(chip[1], chip[2], true)
      end
      island[#island + 1] = seg(" ", nil, true)
      island[#island + 1] = seg(icons.cap_r, "IslandCap")
      add_item(island)

      -- Auto-accept is a mode flag, not a state: a muted middot separates the
      -- island from a bold, info-tinted badge. It trails the island so it
      -- yields with it in the narrowest splits.
      local parent = vim.b[buf].yap_subagent_parent
      local auto = state.auto_accept[buf]
        or (parent and vim.api.nvim_buf_is_valid(parent) and state.auto_accept[parent])
      if not inactive and auto then
        add_item({ seg("auto-approval", "Auto") }, " · ")
      end
    end

    if has_item then
      left[#left + 1] = seg(" ", "Idle")
    end
    return left
  end

  -- Turn-wide cache read-hit rate from cumulative usage: cache_read divided by
  -- total turn input (prompt + cache_read + cache_write). Writes are not hits.
  -- Hide only when cache fields are absent or total input is zero.
  local function cache_percent(t)
    if not t then
      return nil
    end
    if t.cache_read == nil and t.cache_write == nil then
      return nil -- provider reported no cache status: hide (never fake 0%)
    end
    local prompt = tonumber(t.prompt) or 0
    local cache_read = tonumber(t.cache_read) or 0
    local cache_write = tonumber(t.cache_write) or 0
    local total_input = prompt + cache_read + cache_write
    if total_input <= 0 then
      return nil
    end
    return math.min(cache_read / total_input * 100, 100)
  end

  -- Cache is a warning, not a permanent chip: `⧉ NN%` in the warning color
  -- only while the read-hit rate is unusually low. A healthy cache is
  -- invisible; absent cache data is never faked as 0%.
  local function cache_parts()
    local pct = cache_percent(state.live_usage[buf] or state.last_turn[buf])
    if not pct or pct >= CACHE_WARN_PCT then
      return nil
    end
    local num = pct < 1 and string.format("%.1f%%", pct) or string.format("%.0f%%", pct)
    return { { icons.cache .. " ", "Count" }, { num, "Needs" } }
  end

  -- The context percentage is a muted reading, not a meter or a warning: it
  -- shares the spend island's dim Count color so the stats rail recedes
  -- behind the identity. This is the island body; the pill adds its padding.
  local function context_parts()
    local t = state.live_usage[buf] or state.last_turn[buf]
    local ctx = t and tonumber(t.context_window) or nil
    local prompt = t and tonumber(t.context_prompt or t.prompt) or nil
    if not ctx or ctx <= 0 or not prompt or prompt <= 0 then
      return nil
    end

    local pct = math.min(prompt / ctx * 100, 100)
    local shown = math.max(0, math.floor(pct + 0.5))
    local icon = icons.context ~= "" and icons.context .. " " or ""
    return { { icon .. shown .. "%", "Count" } }
  end

  -- The context island carries the turn's token economy: the context reading
  -- and, beside it, the cache warning once the read-hit rate drops. The
  -- warning never gets an island of its own, so the right rail keeps one
  -- surface for the turn. A warning with no context reading to join (a
  -- provider that reported no window) still shows, alone in the island.
  local function context_island(show_context, show_cache)
    local body = {}
    for _, part in ipairs((show_context and context_parts()) or {}) do
      body[#body + 1] = part
    end
    local cache = show_cache and cache_parts() or nil
    if cache then
      if #body > 0 then
        body[#body + 1] = { " │ ", "Sep" }
      end
      for _, part in ipairs(cache) do
        body[#body + 1] = part
      end
    end
    if #body == 0 then
      return nil
    end
    table.insert(body, 1, { " ", "Count" })
    body[#body + 1] = { " ", "Count" }
    return body
  end

  local function phrase(icon, text)
    return icon ~= "" and icon .. " " .. text or text
  end

  -- Accumulated usage excludes the live turn. Add it once and preserve the
  -- distinction between a known zero and an unreported price.
  local usage = state.live_usage[buf] or {}
  local opened = vim.b[buf].yap_usage or {}
  local lifetime = vim.b[buf].yap_session_usage or {}
  local function cost(base)
    if base.cost ~= nil or usage.cost ~= nil then
      return string.format("$%.4g", (base.cost or 0) + (usage.cost or 0))
    end
  end
  local opened_cost, lifetime_cost = cost(opened), cost(lifetime)
  local lifetime_tokens = (lifetime.prompt or 0)
    + (lifetime.completion or 0)
    + (usage.prompt or 0)
    + (usage.completion or 0)

  local function usage_segment(mode, show_context, show_cache)
    local ledger = {}
    if (mode == "full" or mode == "prices") and opened_cost and opened_cost ~= lifetime_cost then
      ledger[#ledger + 1] = { phrase(icons.since, opened_cost), "Count" }
    end
    if mode ~= "none" then
      local tokens = mode == "full" and lifetime_tokens > 0 and util.fmt_tokens(lifetime_tokens) or nil
      local total = tokens and lifetime_cost and (tokens .. " · " .. lifetime_cost) or tokens or lifetime_cost
      if total then
        if #ledger > 0 then
          ledger[#ledger + 1] = { " │ ", "Sep" }
        end
        ledger[#ledger + 1] = { phrase(icons.total, total), "Count" }
      end
    end

    local island = context_island(show_context, show_cache)
    if #ledger == 0 and not island then
      return nil
    end
    local segs = {}
    local function pill(parts)
      segs[#segs + 1] = seg(" ", "Idle")
      segs[#segs + 1] = seg(icons.cap_l, "IslandCap")
      for _, part in ipairs(parts) do
        segs[#segs + 1] = seg(part[1], part[2], true, part[2] == "Model")
      end
      segs[#segs + 1] = seg(icons.cap_r, "IslandCap")
    end
    if #ledger > 0 then
      table.insert(ledger, 1, { " ", "Count" })
      ledger[#ledger + 1] = { " ", "Count" }
      pill(ledger)
    end
    if island then
      pill(island)
    end
    segs[#segs + 1] = seg(" ", "Idle")
    return segs
  end

  -- The identity is one fused island: the title and the model share a single
  -- pill, separated by a muted divider, and differ by color and weight rather
  -- than by surface — the title italic, the model italic and bold. An inactive
  -- window keeps its label inside the island; a session with only one half
  -- renders that half alone.
  local function center_segments(title_max, show_model)
    if inactive then
      local text = session.label(vim.b[buf].yap_path, title)
      if not text or text == "" then
        return nil
      end
      return {
        seg(icons.cap_l, "IslandCap"),
        seg(" " .. view.truncate_display(text, title_max) .. " ", "Model", true, true),
        seg(icons.cap_r, "IslandCap"),
      }
    end

    local shortened
    if title and title ~= "" and title_max > 0 then
      shortened = view.truncate_display(title, title_max)
      if vim.fn.strdisplaywidth(shortened) > title_max then
        shortened = "…"
      end
    end

    local center = {}
    if shortened and shortened ~= "" and show_model and model and model ~= "" then
      center[1] = seg(icons.cap_l, "IslandCap")
      center[2] = seg(" " .. shortened, "Description", true, true)
      center[3] = seg(" │ ", "Sep", true)
      center[4] = seg(model .. " ", "Model", true, true)
      center[5] = seg(icons.cap_r, "IslandCap")
    elseif shortened and shortened ~= "" then
      center[1] = seg(shortened, "Description", false, true)
    elseif show_model and model and model ~= "" then
      center[1] = seg(icons.cap_l, "IslandCap")
      center[2] = seg(" " .. model .. " ", "Model", true, true)
      center[3] = seg(icons.cap_r, "IslandCap")
    end
    return #center > 0 and center or nil
  end

  local function render(left, center, usage, left_width, right_width, centered)
    local parts = {}
    for _, s in ipairs(left) do
      parts[#parts + 1] = render_seg(s)
    end
    -- Balance the side clusters so the island lands at the true midpoint.
    if centered and left_width < right_width then
      parts[#parts + 1] = string.rep(" ", right_width - left_width)
    end
    parts[#parts + 1] = "%="
    if center then
      for _, s in ipairs(center) do
        parts[#parts + 1] = render_seg(s, true)
      end
      parts[#parts + 1] = "%="
      if centered and right_width < left_width then
        parts[#parts + 1] = string.rep(" ", left_width - right_width)
      end
    end
    if usage then
      for _, s in ipairs(usage) do
        parts[#parts + 1] = render_seg(s, true)
      end
    end
    return table.concat(parts, "")
  end

  -- Reading variants, richest first. The spend island thins before the context
  -- reading: all-time tokens, then since-open cost, then all-time cost, then
  -- the island itself. The cache warning rides inside the context island and
  -- gives way before the last cost figure, so a warning never hides the price;
  -- it returns alone only when nothing else fits. Each rung is narrower than
  -- the one before, so a failed fit never hides a richer variant that would
  -- have worked.
  local VARIANTS = {
    { mode = "full", cache = true },
    { mode = "prices", cache = true },
    { mode = "total", cache = true },
    { mode = "total", cache = false },
    { mode = "none", cache = true },
    { mode = "none", cache = false },
  }

  local show_rollup, show_id = true, true
  local show_model, show_context = true, true
  local title_max, variant = 40, 1
  local left = left_segments(show_rollup, show_id)
  local left_width = width_of(left)
  while true do
    local step = VARIANTS[variant] or { mode = "none", cache = false }
    local center = center_segments(title_max, show_model)
    local right = not inactive and usage_segment(step.mode, show_context, step.cache) or nil
    local right_width = right and width_of(right) or 0
    local fits = left_width + right_width <= width
    if center then
      fits = width_of(center) + 2 * (math.max(left_width, right_width) + 1) <= width
    end
    if fits then
      return render(left, center, right, left_width, right_width, center ~= nil)
    end
    if VARIANTS[variant + 1] then
      variant = variant + 1
    elseif show_rollup then
      show_rollup = false
      left = left_segments(show_rollup, show_id)
      left_width = width_of(left)
    elseif show_id then
      show_id = false
      left = left_segments(show_rollup, show_id)
      left_width = width_of(left)
    elseif show_context then
      show_context = false
    elseif show_model and not inactive then
      show_model = false
    elseif title_max > 0 then
      -- At this point there are no right-hand fields. Fit the title/label
      -- directly into the space left by the centered layout.
      local caps = inactive and (vim.fn.strdisplaywidth(icons.cap_l .. icons.cap_r) + 2) or 0
      title_max = math.max(0, math.min(title_max - 1, width - 2 * (left_width + 1) - caps))
      if title_max == 0 then
        show_model = false
      end
    else
      return render(left, nil, nil, left_width, 0, false)
    end
  end
end

--- Winbar expression: the winbar is set to a self-evaluating `%!` call of
--- this function, so it always reflects current buffer state on redraw —
--- no imperative refresh calls anywhere.
function M.winbar(buf)
  -- The %! expression is evaluated in the current window/buffer context, even
  -- when drawing another window's bar; g:actual_curbuf is only set for %{}
  -- items. g:statusline_winid is the only thing that identifies the window
  -- being drawn, so resolve both the window and its buffer from it — falling
  -- back to the current window/buffer for direct (non-statusline) calls and
  -- for a stale or zero statusline window id.
  local win = tonumber(vim.g.statusline_winid)
  if not win or win <= 0 or not vim.api.nvim_win_is_valid(win) then
    win = vim.api.nvim_get_current_win()
  end
  if buf == nil then
    buf = vim.api.nvim_win_get_buf(win)
  end
  return render_winbar(buf, win)
end

--- Drop a buffer's cached title (BufWipeout). The changedtick check already
--- invalidates on buffer-number reuse; this releases the entry sooner.
function M.clear_desc(buf)
  title_cache[buf] = nil
end

--- The herdr-style rollup for a statusline/tabline: `<waiting icon>N` when
--- N open yap sessions await the user's reply, "" otherwise. The winbar
--- shows the same chip, so this is the reusable segment for global
--- visibility.
function M.overview()
  if guard_visible() then
    return ""
  end
  local n = session_counts().waiting
  return n > 0 and (require("harness").config.icons.waiting .. n) or ""
end

local function define_winbar_hl()
  local links = {
    Model = "Keyword",
    Description = "Title",
    Busy = "DiagnosticOk",
    Done = "DiagnosticOk",
    Idle = "Comment",
    Error = "DiagnosticError",
    Approval = "DiagnosticError",
    Needs = "DiagnosticWarn",
  }
  for name, link in pairs(links) do
    view.link("Yap" .. name, link)
  end
  -- The busy beacon and the running tool's fold line share one live-updated
  -- color, so the animated face and the fold's elapsed time tint in lockstep;
  -- the tick re-tints both.
  local busy = spinner.color()
  vim.api.nvim_set_hl(0, "YapBusySpin", { default = true, fg = busy })
  vim.api.nvim_set_hl(0, "YapBusyText", { default = true, fg = busy, italic = true })
  -- The island is a raised pill: a theme-aware background (NormalFloat,
  -- falling back to Visual) with the chip foregrounds pulled from the
  -- linked groups above so user `:hi YapBusy` overrides still win.
  local function attr(group, key)
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
    if ok and hl and hl[key] then
      return hl[key]
    end
  end
  local bg = attr("NormalFloat", "bg") or attr("Visual", "bg") or attr("Normal", "bg")
  local bar_bg = attr("WinBar", "bg") or attr("Normal", "bg")
  local inactive_bg = attr("WinBarNC", "bg") or attr("Normal", "bg")
  local fg = attr("WinBar", "fg") or attr("StatusLine", "fg")
  -- Recompute theme-owned surfaces on ColorScheme: caps use the bar's
  -- background, while padding and both counts share one opaque pill.
  vim.api.nvim_set_hl(0, "YapIslandCap", { fg = bg, bg = bar_bg })
  vim.api.nvim_set_hl(0, "YapIslandCapNC", { fg = bg, bg = inactive_bg })
  vim.api.nvim_set_hl(0, "YapIsland", { fg = fg, bg = bg })
  -- The rollup chip divider recedes behind the semantic chip colors: the
  -- same raised surface, but a quiet Comment/NonText foreground.
  vim.api.nvim_set_hl(0, "YapIslandSep", { fg = attr("Comment", "fg") or attr("NonText", "fg") or fg, bg = bg })
  -- Spend and context figures share the description's Title foreground, so
  -- the stats rail reads in the same voice as the session title.
  vim.api.nvim_set_hl(
    0,
    "YapIslandUprightCount",
    { fg = attr("YapDescription", "fg") or attr("Title", "fg") or fg, bg = bg }
  )
  vim.api.nvim_set_hl(0, "YapIslandBusy", { fg = attr("YapBusy", "fg"), bg = bg })
  vim.api.nvim_set_hl(0, "YapIslandNeeds", { fg = attr("YapNeeds", "fg"), bg = bg })
  vim.api.nvim_set_hl(0, "YapIslandUprightNeeds", { fg = attr("YapNeeds", "fg"), bg = bg })
  vim.api.nvim_set_hl(0, "YapIslandError", { fg = attr("YapError", "fg"), bg = bg })
  vim.api.nvim_set_hl(0, "YapIslandApproval", { fg = attr("YapApproval", "fg"), bg = bg })
  vim.api.nvim_set_hl(0, "YapIslandIdle", { fg = attr("YapIdle", "fg") or fg, bg = bg })
  vim.api.nvim_set_hl(0, "YapSubagent", {
    default = true,
    fg = attr("DiagnosticWarn", "fg") or fg,
    bold = true,
  })
  vim.api.nvim_set_hl(0, "YapIslandSubagent", {
    fg = attr("YapSubagent", "fg"),
    bg = bg,
    bold = true,
  })
  -- A bold info-colored label distinguishes the mode from session state.
  vim.api.nvim_set_hl(0, "YapAuto", {
    default = true,
    fg = attr("DiagnosticInfo", "fg") or fg,
    bold = true,
  })
  -- Winbar text styles are aliases so theme colors and other attributes
  -- stay intact while the title and model stay italic and right-side items
  -- explicitly reset italics from linked theme groups.
  local function styled_hl(name, source, italic)
    local attrs = vim.api.nvim_get_hl(0, { name = source, link = false })
    attrs.italic = italic
    vim.api.nvim_set_hl(0, name, attrs)
  end
  for _, group in ipairs({ "Model", "Description" }) do
    styled_hl("YapCursive" .. group, "Yap" .. group, true)
  end
  -- The model identifier is cursive and bold so it stays distinct from the
  -- title even when a colorscheme lets the two foregrounds converge.
  local model_attrs = vim.api.nvim_get_hl(0, { name = "YapCursiveModel", link = false })
  model_attrs.bg = bg
  model_attrs.bold = true
  model_attrs.italic = true
  vim.api.nvim_set_hl(0, "YapIslandCursiveModel", model_attrs)
  local desc_attrs = vim.api.nvim_get_hl(0, { name = "YapCursiveDescription", link = false })
  desc_attrs.bg = bg
  vim.api.nvim_set_hl(0, "YapIslandCursiveDescription", desc_attrs)
  styled_hl("YapUprightIdle", "YapModel", false)
  for _, group in ipairs({ "Error", "Needs" }) do
    styled_hl("YapUpright" .. group, "Yap" .. group, false)
  end
end

define_winbar_hl()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapWinbarHl", { clear = true }),
  callback = define_winbar_hl,
})

return M
