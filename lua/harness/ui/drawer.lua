-- The ONE fixed-height bottom-drawer pattern shared by every Yap panel —
-- the live tool tail (live()), the guard board (guard()) and the scratch
-- queue (<leader>s). A single persistent buffer per panel, never duplicated,
-- always a bottom split under the panel's own anchor window, closed back to
-- the window it was toggled from.

local M = {}

local state = require("harness.state")

local drawer_anchor = {} -- drawer bufnr -> owner window id

-- Number of ordinary (non-floating) windows in a tabpage. Floats appear in
-- tabpage_list_wins but cannot keep a tab alive: only ordinary windows count
-- when deciding whether closing a drawer would raise E444.
local function normal_windows(tab)
  local n = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      n = n + 1
    end
  end
  return n
end

--- The shared panel window options. `editable` marks the scratch buffer; the
--- read-only panels (tail, guard) additionally drop line numbers and the
--- sign column so a streaming projection reads as a dashboard, not a buffer.
--- Writes are window-local: these panels must not change editor defaults.
function M.style(win, opts)
  opts = opts or {}
  vim.api.nvim_set_option_value("winfixheight", true, { win = win, scope = "local" })
  -- Panels are plain windows, never 'winfixbuf'-pinned: :e and file pickers
  -- must be able to reuse them like any other window. Their buffers survive
  -- (bufhidden = hide) and reopen via their toggle (<leader>b / <leader>t /
  -- <leader>s), so clobbering a panel view never loses data.
  -- The session winbar is for sessions; the guard sets its own.
  vim.api.nvim_set_option_value("winbar", "", { win = win, scope = "local" })
  if not opts.editable then
    vim.api.nvim_set_option_value("number", false, { win = win, scope = "local" })
    vim.api.nvim_set_option_value("relativenumber", false, { win = win, scope = "local" })
    vim.api.nvim_set_option_value("signcolumn", "no", { win = win, scope = "local" })
    -- A drawer split below the session inherits the session's badge
    -- 'statuscolumn' ("%#SignColumn# %s"), which renders a one-cell gutter
    -- even with 'signcolumn' off. That gutter is a session presentation
    -- concern, not a panel one, and it silently eats one text column: the
    -- tail's rule separator (drawn to nvim_win_get_width, which does not
    -- subtract the status column) overflows by exactly one cell.
    vim.api.nvim_set_option_value("statuscolumn", "", { win = win, scope = "local" })
    vim.api.nvim_set_option_value("cursorline", true, { win = win, scope = "local" })
    -- Long single commands (a fetch with many flags, a long git line)
    -- have no shell operator to break at, so soft-wrap them at word
    -- boundaries with a hanging indent. Display-only: 'linebreak' never
    -- inserts newlines, so folds and per-line highlights are unaffected.
    vim.api.nvim_set_option_value("wrap", true, { win = win, scope = "local" })
    vim.api.nvim_set_option_value("linebreak", true, { win = win, scope = "local" })
    vim.api.nvim_set_option_value("breakindent", true, { win = win, scope = "local" })
  end
end

-- Close one drawer window. A drawer that is the tab's last ordinary window
-- cannot be nvim_win_close'd (E444); :q on it closes the tab instead, the
-- same as native :q on a last window.
local function close_win(win)
  local tab = vim.api.nvim_win_get_tabpage(win)
  if normal_windows(tab) <= 1 then
    vim.api.nvim_set_current_win(win)
    vim.cmd("q")
  else
    vim.api.nvim_win_close(win, true)
  end
end

--- Half the anchor window's height, for the large read-only panels (guard,
--- tail). Split heights are row counts, so a drawer at this height takes half
--- the anchor window while the anchor keeps the other half. Basing the height
--- on the anchor (not the whole screen) keeps a second stacked panel from
--- squeezing the session out: the guard board and live tail share the bottom
--- half instead of each claiming half the tab. Falls back to half the screen
--- when the anchor is gone (the session has no visible window).
function M.half_screen(win)
  if win and vim.api.nvim_win_is_valid(win) then
    return math.max(1, math.floor(vim.api.nvim_win_get_height(win) / 2))
  end
  return math.max(1, math.floor(vim.o.lines / 2))
end

--- Close every window showing `bufnr`, restoring focus to the window the
--- drawer was toggled from (its stored anchor). Returns true when a window
--- was closed.
local function close_windows(bufnr)
  local closed = false
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_is_valid(win) then
      close_win(win)
      closed = true
    end
  end
  local anchor = drawer_anchor[bufnr]
  if anchor and vim.api.nvim_win_is_valid(anchor) then
    vim.api.nvim_set_current_win(anchor)
  end
  drawer_anchor[bufnr] = nil
  return closed
end

--- First window in `tab` showing `buf`, or nil. Restricts the search to one
--- tabpage so the guard board and live tail stay stacked in the same tab even
--- when the same (global) buffer is shown elsewhere.
function M.win_in_tab(buf, tab)
  if not buf then
    return nil
  end
  tab = tab or vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab then
      return win
    end
  end
  return nil
end

--- The window a drawer splits under by default: the current window when it
--- shows `owner` (stay where the user toggled from), else the first window
--- showing `owner` in this tab, else nil (split the current window).
function M.owner_window(owner)
  local cur = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(cur) == owner then
    return cur
  end
  return M.win_in_tab(owner)
end

local function utility_style(win, opts)
  M.style(win, opts)
  vim.api.nvim_set_option_value("statusline", "", { win = win, scope = "local" })
  vim.api.nvim_set_option_value("spell", false, { win = win, scope = "local" })
  vim.api.nvim_set_option_value("foldmethod", "manual", { win = win, scope = "local" })
  vim.api.nvim_set_option_value("foldenable", false, { win = win, scope = "local" })
end

--- Tab-local utility toggle. `anchor` may name Guard's window; scratch and
--- tail calls sharing it reuse one companion window. `focus` makes an external
--- invocation focus an existing utility rather than close it.
function M.utility(owner, bufnr, height, opts, anchor)
  opts = opts or {}
  local tab = vim.api.nvim_get_current_tabpage()
  if anchor and (not vim.api.nvim_win_is_valid(anchor) or vim.api.nvim_win_get_tabpage(anchor) ~= tab) then
    anchor = nil
  end
  local current = vim.api.nvim_get_current_win()
  local visible = vim.api.nvim_win_get_buf(current) == bufnr and current or M.win_in_tab(bufnr, tab)
  if visible then
    if opts.focus and visible ~= vim.api.nvim_get_current_win() then
      vim.api.nvim_set_current_win(visible)
      return visible
    end
    local origin = vim.w[visible].yap_utility_origin
    close_win(visible)
    if origin and vim.api.nvim_win_is_valid(origin) and vim.api.nvim_win_get_tabpage(origin) == tab then
      vim.api.nvim_set_current_win(origin)
    end
    return nil
  end
  if anchor then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local slot = vim.w[win].yap_companion
      if slot and slot.anchor == anchor and slot.buf == vim.api.nvim_win_get_buf(win) then
        vim.api.nvim_win_set_buf(win, bufnr)
        vim.api.nvim_set_current_win(win)
        utility_style(win, opts)
        vim.w[win].yap_companion = { anchor = anchor, buf = bufnr }
        vim.w[win].yap_utility_origin = anchor
        return win
      end
    end
  end
  local origin = anchor or M.owner_window(owner) or vim.api.nvim_get_current_win()
  local win = M.open_at(bufnr, height, opts, "below", origin, true)
  utility_style(win, opts)
  vim.w[win].yap_utility_origin = origin
  if anchor then
    vim.w[win].yap_companion = { anchor = anchor, buf = bufnr }
  end
  return win
end

--- Open or close a fixed-height drawer below the session window. Anchoring the
--- split to a window showing `owner` keeps the drawer in the session's own
--- column when the session shares a vertical split — splitting the anchor
--- window means the drawer never spans the whole tab. Returns the new window
--- when opened, nil when closed.
function M.toggle(owner, bufnr, height, opts)
  return M.open_at(bufnr, height, opts, "below", M.owner_window(owner))
end

--- Open `bufnr` as a drawer at an explicit anchor, or close it when already
--- visible (toggle). `split` is "below" (default) or "above"; `anchor` is the
--- window to split. The guard board passes the live tail's window to stack
--- above it; the live tail passes the guard window to stack below it — both
--- sides of the one canonical session → guard → log column.
function M.open_at(bufnr, height, opts, split, anchor, opening)
  opts = opts or {}
  split = split or "below"
  if not opening and close_windows(bufnr) then
    return nil
  end

  -- nvim_open_win with an explicit split/win is deterministic: it splits the
  -- anchor window itself (no :belowright + current-window dance) and no
  -- autocommands can reshuffle the fresh layout mid-open. Splitting the
  -- anchor redistributes its height to the new window; a fixed-height drawer
  -- anchor ('winfixheight') would refuse to yield, so the split would steal
  -- the space from the session above instead and collapse it. Drop the flag
  -- for the span of the split, then restore it — the two drawers share the
  -- anchor's column rather than squeezing the session out.
  local anchor_fixed
  if anchor and vim.api.nvim_win_is_valid(anchor) then
    anchor_fixed = vim.wo[anchor].winfixheight
    vim.api.nvim_set_option_value("winfixheight", false, { win = anchor, scope = "local" })
  end
  local win = vim.api.nvim_open_win(bufnr, true, {
    split = split,
    win = anchor or 0,
    height = height,
    noautocmd = true,
  })
  M.style(win, opts)
  if anchor and vim.api.nvim_win_is_valid(anchor) then
    vim.api.nvim_set_option_value("winfixheight", anchor_fixed, { win = anchor, scope = "local" })
  end
  drawer_anchor[bufnr] = anchor
  return win
end

--- Close every window showing `buf`, keeping the drawer buffer itself so it
--- can be reopened. `owner` is the session buffer the drawer belongs to.
function M.close(buf, owner)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      local tab = vim.api.nvim_win_get_tabpage(win)
      if normal_windows(tab) > 1 then
        vim.api.nvim_win_close(win, true)
      elseif state.pending_approvals[owner] and win == vim.api.nvim_get_current_win() then
        -- Inspect + :only while focused on the tail: keep the review
        -- visible, not an empty replacement buffer. guard() still works
        -- from this window even when the session is hidden.
      else
        -- Keep the drawer buffer available to reopen later. Clear any pin
        -- options for the swap; its replacement is an ordinary empty buffer,
        -- not a drawer, so a pin stays cleared.
        vim.api.nvim_set_option_value("winfixbuf", false, { win = win, scope = "local" })
        vim.api.nvim_set_option_value("winfixheight", false, { win = win, scope = "local" })
        vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(false, true))
      end
    end
  end
  drawer_anchor[buf] = nil
end

return M
