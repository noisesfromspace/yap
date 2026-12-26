local M = {}

local paths = require("harness.path")
local structure = require("harness.model.structure")
local parse = structure.parse
local lower_bound = structure.lower_bound
local tool_region = structure.tool_region
local HEAD = structure.HEAD
local TOOL_OPEN = structure.TOOL_OPEN

-- Badge precedence (R-folding): one leading badge per unit, lowest rank wins.
local RANK = {
  error = 1,
  timeout = 2,
  exit = 3,
  denied = 4,
  -- A privileged (sudo/doas) command outranks the plain approval check: the
  -- escalation is the more informative fact and implies the guard fired.
  privileged = 5,
  approved = 6,
  cleared = 7,
  forked = 8,
  -- A skill read is informational: any abnormal outcome or guard decision
  -- (a denied read, an error) outranks it.
  skill = 9,
  -- A subagent delegation, an MCP tool call and a bash program icon are
  -- informational too, so they sit below every outcome, guard and privilege
  -- marker above.
  subagent = 10,
  mcp = 11,
  program = 12,
  -- Named tool icons are informational, below every outcome and guard.
  tool_identity = 13,
  -- A compaction cut marker is informational, below every tool outcome.
  compact = 14,
  -- The send prelude (session resumed, a model or cwd change, a cost
  -- override) is a display-only note, so it never competes with the above.
  prelude = 15,
  -- The other user-gap notes (cleared output, a stopped/cancelled turn, a
  -- fork record) are equally display-only; each is its own region so none of
  -- them ever compete with anything above.
  cleared_note = 16,
  stopped_note = 17,
  forked_note = 18,
  -- The turn-reading marker folds as its own note region.
  reading_note = 19,
}

-- `kind` selects the sign-column glyph; `n` carries the suffix (a denial
-- count or an exit code). `label` stays text for the symbol picker.
local function badge(kind, label, hl, rank, n)
  return { kind = kind, label = label, hl = hl, rank = rank, n = n }
end

local function pick_badge(cands)
  local best
  for _, c in ipairs(cands) do
    if c and (not best or c.rank < best.rank) then
      best = c
    end
  end
  return best
end

-- Exit-code classification for the sign glyph (R-folding). The full
-- `[exit code N]` line stays in the tool result body.
local function exit_kind(code)
  if code and code < 0 then
    return "killed"
  elseif code == 126 then
    return "not_executable"
  elseif code == 127 then
    return "not_found"
  elseif code and code >= 128 then
    return "killed"
  end
  return "failed"
end

-- Human words for the exit badge's symbol-picker label.
local EXIT_WORD = {
  failed = "failed",
  not_found = "not found",
  not_executable = "not executable",
  killed = "killed by signal",
}

-- Guard decisions keyed by tool start. Returns candidate badges and the
-- latest decision timestamp (foldtext shows it). A guard timeout and a
-- process timeout share one color.
local function guard_candidates(p, start)
  local list = p.guard_decisions
  local lo = lower_bound(list, "tool_start", start)
  if not list[lo] or list[lo].tool_start > start then
    return nil, nil
  end
  local counts, date = {}, nil
  for i = lo, #list do
    local d = list[i]
    if d.tool_start > start then
      break
    end
    counts[d.outcome] = (counts[d.outcome] or 0) + 1
    date = d.ts or date
  end
  local cands = {}
  local function add(outcome, kind, label, hl, rank)
    local n = counts[outcome]
    if n then
      cands[#cands + 1] = badge(kind, "[" .. label .. (n > 1 and " ×" .. n or "") .. "] ", hl, rank, n)
    end
  end
  add("timeout", "timeout", "Timed out", "YapBadgeError", RANK.timeout)
  add("denied", "denied", "Denied", "YapBadgeError", RANK.denied)
  add("auto-approved", "auto_approved", "Auto-approved", "YapBadgeComment", RANK.approved)
  add("approved", "approved", "Approved", "YapBadgeComment", RANK.approved)
  return cands, date
end

--- An abnormal tool outcome's candidate badge, or nil when the tool completed
--- normally. Keyed by the tool region's start line.
local function outcome_candidate(p, tool_start)
  local list = p.tool_outcomes
  local i = lower_bound(list, "tool_start", tool_start)
  local d = list[i]
  if d and d.tool_start == tool_start then
    if d.outcome == "error" then
      return badge("error", "[Error] ", "YapBadgeError", RANK.error)
    elseif d.outcome == "timeout" then
      return badge("timeout", "[Timed out] ", "YapBadgeError", RANK.timeout)
    elseif d.outcome == "exit" then
      local code = d.code or 0
      -- Exit code 1 is the generic failure: show the ordinary error symbol,
      -- not a numbered exit glyph. The full `[exit code 1]` line stays in
      -- the tool result body.
      if code == 1 then
        return badge("error", "[Error] ", "YapBadgeError", RANK.error)
      end
      local label = code < 0 and "[killed by signal] " or ("[exit %d: %s] "):format(code, EXIT_WORD[exit_kind(code)])
      return badge("exit", label, "YapBadgeWarn", RANK.exit, code)
    end
  end
  return nil
end

--- `[Cleared]` when :YapClear replaced this tool's result body.
local function cleared_candidate(p, tool_start)
  local r = tool_region(p, tool_start)
  if r and r.cleared then
    return badge("cleared", "[Cleared] ", "YapBadgeComment", RANK.cleared)
  end
  return nil
end

--- A bash call's parsed program trail, keyed by tool start: the distinct
--- command names it ran (wrappers stripped) and whether any was reached
--- through sudo/doas. Emitted with the header, so it is available while the
--- tool still runs.
local function bash_program(p, tool_start)
  local list = p.tool_programs
  local i = lower_bound(list, "tool_start", tool_start)
  local d = list[i]
  if d and d.tool_start == tool_start then
    return d
  end
  return nil
end

-- Fill tiers for an answer's context reading: muted while there is room,
-- the warn color once a compaction is in sight, the error color at the edge
-- of the window.
local READING_WARN_PCT = 60
local READING_EDGE_PCT = 85

local function reading_hl(pct)
  if pct >= READING_EDGE_PCT then
    return "YapBadgeError"
  elseif pct >= READING_WARN_PCT then
    return "YapBadgeWarn"
  end
  return "YapBadgeComment"
end

--- The reading a finished turn left at the end of its answer block, resolved
--- for display: the context fill as a whole percentage, the model that
--- produced the reply and the turn's cost. Keyed by the `# @assistant`
--- heading the turn belongs to (structure.attach_assistant assigns it), so
--- every answer in the transcript reports its own turn instead of the one
--- that happens to be latest. Scans only the block's own slice of the event
--- list. Returns nil when the block holds no reading.
---@return {pct:integer|nil, model:string|nil, cost:string|nil}|nil
local function answer_reading(p, start, finish)
  local list = p.events
  local i = lower_bound(list, "line", start + 1)
  while list[i] and list[i].line <= finish do
    local d = list[i]
    if d.kind == "turn_reading" and d.assistant == start then
      local r = { model = d.model }
      if d.context_window and d.context_window > 0 and d.context_prompt and d.context_prompt > 0 then
        r.pct = math.min(math.floor(d.context_prompt / d.context_window * 100 + 0.5), 100)
      end
      if d.cost and d.cost > 0 then
        r.cost = ("$%.4g"):format(d.cost)
      end
      return r
    end
    i = i + 1
  end
  return nil
end

-- A fork is a session-level fact, so it badges the frontmatter block.
local function frontmatter_candidates(p)
  for _, d in ipairs(p.events) do
    if d.kind == "session_forked" then
      return { badge("forked", "[Forked] ", "YapBadgeComment", RANK.forked) }
    end
  end
  return {}
end

--- A `read` whose target lies under skills_dir is a skill load, worth its own
--- marker. Detection keys off the tool header (name + arguments), so it uses
--- the transcript's own record and never guesses from result content.
local function normalize_path(p)
  return paths.expand_home(p):gsub("/+$", "")
end

-- The read tool accepts a trailing :START-END line range on the path; strip
-- it before comparing, mirroring agent/tools/read.go's splitPathRange.
local function strip_line_range(p)
  local colon = p:match("^.*():")
  if not colon then
    return p
  end
  local suffix = p:sub(colon + 1)
  if suffix:match("^%d+$") or suffix:match("^%d+%-%d*$") or suffix:match("^%d*%-%d+$") then
    return p:sub(1, colon - 1)
  end
  return p
end

-- Decode a tool region's header JSON from just the header lines (single-line
-- form, or the few JSON lines of a pretty-printed multi-line header). A
-- targeted fetch keeps badge sync off the streaming critical path, where a
-- full-buffer read per reconcile would cost O(n) on every append. Kept in
-- sync with structure.decode_header, which decodes the same JSON from a full
-- line list.
local function tool_header(buf, r)
  if not r.header_finish then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, r.start - 1, r.header_finish, false)
  local text
  if r.header_finish == r.start then
    text = (lines[1] or ""):match("^<!%-%- yap:tool (.+) %-%->%s*$")
  else
    local acc = {}
    for i = 2, #lines - 1 do
      acc[#acc + 1] = lines[i]
    end
    text = table.concat(acc, "\n")
  end
  if not text then
    return nil
  end
  local ok, h = pcall(vim.json.decode, text)
  if ok and type(h) == "table" and h.id and h.name then
    return h
  end
  return nil
end

local function skill_candidate(p, buf, start)
  local r = tool_region(p, start)
  if not r then
    return nil
  end
  local h = tool_header(buf, r)
  if not h or h.name ~= "read" then
    return nil
  end
  local args = h.arguments
  local path = type(args) == "table" and (args.file_path or args.path) or nil
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local dir = require("harness").config.skills_dir
  if not dir or dir == "" then
    return nil
  end
  dir = normalize_path(dir)
  path = normalize_path(strip_line_range(path))
  if path == dir or vim.startswith(path, dir .. "/") then
    return badge("skill", "[skill] ", "YapBadgeComment", RANK.skill)
  end
  return nil
end

-- MCP tools and a lazy server's loader share the `mcp_` prefix (R-mcp), so
-- one prefix match covers every configured server and runtime-invented tool.
local MCP_PREFIX = "mcp_"

local function mcp_candidate(p, buf, start)
  local r = tool_region(p, start)
  if not r then
    return nil
  end
  local h = tool_header(buf, r)
  if not h or type(h.name) ~= "string" or h.name:sub(1, #MCP_PREFIX) ~= MCP_PREFIX then
    return nil
  end
  return badge("mcp", "[mcp] ", "YapBadgeComment", RANK.mcp)
end

--- A `subagent` tool call delegates a child session, worth its own marker.
--- Like the skill badge, detection keys off the tool header's name only.
local function subagent_candidate(p, buf, start)
  local r = tool_region(p, start)
  if not r then
    return nil
  end
  local h = tool_header(buf, r)
  if not h or h.name ~= "subagent" then
    return nil
  end
  return badge("subagent", "[subagent] ", "YapBadgeComment", RANK.subagent)
end

local TOOL_LABELS = {
  close_session = "Close",
  search = "search",
  glob = "glob",
  fetch = "fetch",
  models = "models",
  sessions = "sessions",
}

local function tool_identity_candidate(p, buf, start)
  local r = tool_region(p, start)
  local h = r and tool_header(buf, r)
  local label = h and TOOL_LABELS[h.name]
  if label then
    return badge(h.name, "[" .. label .. "] ", "YapBadgeComment", RANK.tool_identity)
  end
end

--- The winning badge for a unit span, given its structural kind (the unit
--- list from structure.units). A unit that qualifies for several badges shows
--- only the highest-precedence one.
local function resolve(p, kind, start, finish, buf)
  local cands = {}
  if kind == "message:frontmatter" then
    for _, c in ipairs(frontmatter_candidates(p)) do
      cands[#cands + 1] = c
    end
  elseif kind == "region:tool" then
    local outcome = outcome_candidate(p, start)
    if outcome then
      cands[#cands + 1] = outcome
    end
    local guard = guard_candidates(p, start)
    if guard then
      for _, c in ipairs(guard) do
        cands[#cands + 1] = c
      end
    end
    local cleared = cleared_candidate(p, start)
    if cleared then
      cands[#cands + 1] = cleared
    end
    local prog = bash_program(p, start)
    if prog then
      if prog.priv then
        cands[#cands + 1] = badge("privileged", "[sudo] ", "YapBadgeWarn", RANK.privileged)
      end
      if type(prog.progs) == "table" and #prog.progs > 0 then
        cands[#cands + 1] = { kind = "program", label = "[program] ", hl = "YapBadgeComment", rank = RANK.program, progs = prog.progs }
      end
    end
    local skill = skill_candidate(p, buf, start)
    if skill then
      cands[#cands + 1] = skill
    end
    local subagent = subagent_candidate(p, buf, start)
    if subagent then
      cands[#cands + 1] = subagent
    end
    local mcp = mcp_candidate(p, buf, start)
    if mcp then
      cands[#cands + 1] = mcp
    end
    local identity = tool_identity_candidate(p, buf, start)
    if identity then
      cands[#cands + 1] = identity
    end
  elseif kind == "region:error" then
    cands[#cands + 1] = badge("error", "[Error] ", "YapBadgeError", RANK.error)
  elseif kind == "region:compact" then
    cands[#cands + 1] = badge("compact", "[Compact] ", "YapBadgeComment", RANK.compact)
  elseif kind == "region:prelude" then
    cands[#cands + 1] = badge("prelude", "[Context] ", "YapBadgeComment", RANK.prelude)
  elseif kind == "region:tool_output_cleared" then
    cands[#cands + 1] = badge("cleared_note", "[Cleared] ", "YapBadgeComment", RANK.cleared_note)
  elseif kind == "region:turn_stopped" then
    cands[#cands + 1] = badge("stopped_note", "[Stopped] ", "YapBadgeComment", RANK.stopped_note)
  elseif kind == "region:session_forked" then
    cands[#cands + 1] = badge("forked_note", "[Forked] ", "YapBadgeComment", RANK.forked_note)
  elseif kind == "region:turn_reading" then
    cands[#cands + 1] = badge("reading_note", "[Reading] ", "YapBadgeComment", RANK.reading_note)
  end
  return pick_badge(cands)
end

-- Sign-column glyph per badge kind. nerd_font=true uses Nerd Font v3 glyphs
-- from the same family as the winbar icons; nerd_font=false uses the
-- plain-Unicode fallback. The second cell carries a denial count when it fits.
local function glyphs()
  if require("harness").config.nerd_font then
    return {
      error = "", -- nf-fa-times_circle
      timeout = "󰗎", -- nf-md-clock-alert-outline
      exit_failed = "󰀨", -- nf-md-alert-circle
      exit_not_found = "", -- nf-fa-search
      exit_not_executable = "", -- nf-fa-hand_stop_o
      exit_killed = "󰚌", -- nf-md-skull
      denied = "", -- nf-fa-ban
      approved = "", -- nf-fa-check
      auto_approved = require("harness").config.icons.auto_accept,
      cleared = "󰃢", -- nf-md-broom
      forked = "", -- nf-fa-code_fork
      privileged = "", -- nf-fa-key
      subagent = "󱙺", -- nf-md-robot-outline
      mcp = "", -- cod-mcp (U+EC47)
      program = "󰆍", -- nf-md-console
      skill = "󱓷", -- nf-md-book-open-variant
      compact = "󰁄", -- nf-md-arrow_collapse_all
      prelude = "󰋽", -- nf-md-information-outline
      cleared_note = "󰃢", -- nf-md-broom
      stopped_note = "", -- nf-fa-stop
      forked_note = "", -- nf-fa-code_fork
      reading_note = "󰊚", -- nf-md-gauge
      close_session = "󰍃", -- nf-md-logout
      search = "", -- nf-fa-search
      glob = "󰱽", -- nf-md-file-search-outline
      fetch = "", -- nf-fa-download
      models = "󰘚", -- nf-md-chip
      sessions = "󰥔", -- nf-md-clock
    }
  end
  return {
    error = "✗",
    timeout = "⏱",
    exit_failed = "✗",
    exit_not_found = "?",
    exit_not_executable = "⊘",
    exit_killed = "†",
    denied = "⛔",
    approved = "✓",
    auto_approved = require("harness").config.icons.auto_accept,
    cleared = "⌫",
    forked = "⑂",
    privileged = "#",
    subagent = "@",
    mcp = "mc",
    program = "$",
    skill = "§",
    compact = "⤢",
    prelude = "ⓘ",
    cleared_note = "⌫",
    stopped_note = "⏹",
    forked_note = "⑂",
    reading_note = "%",
    close_session = "⏻",
    search = "?",
    glob = "*",
    fetch = "↓",
    models = "M",
    sessions = "≡",
  }
end

-- Program glyphs for bash commands: the sign-column icon for a known command
-- name (and its common aliases), falling back to the generic `program` glyph.
-- The Nerd Font branch uses verified nf-md-* codepoints; the plain branch
-- uses two-letter tags. Detection is exact-name, so aliases are listed
-- explicitly: the allowlist is a curated handful, not a lexicon.
local PROGRAM_GLYPHS = {
  nerd = {
    git = "󰊢", -- nf-md-git
    gh = "󰊤", -- nf-md-github
    hub = "󰊤",
    nix = "󱄅", -- nf-md-nix
    ["nixos-rebuild"] = "󱄅",
    ["nix-shell"] = "󱄅",
    ["nix-build"] = "󱄅",
    ["nix-env"] = "󱄅",
    docker = "󰡨", -- nf-md-docker
    podman = "󰡨",
    make = "󰣪", -- nf-md-hammer
    cmake = "󰣪",
    ninja = "󰣪",
    curl = "", -- nf-fa-download
    wget = "",
    ssh = "󰢩", -- nf-md-console_network
    scp = "󰢩",
    sftp = "󰢩",
    mosh = "󰢩",
    rsync = "󰢩",
    python = "󰌠", -- nf-md-language_python
    python3 = "󰌠",
    pip = "󰌠",
    pip3 = "󰌠",
    node = "󰎙", -- nf-md-nodejs
    npm = "󰎙",
    pnpm = "󰎙",
    yarn = "󰎙",
    bun = "󰎙",
    npx = "󰎙",
    go = "󰟓", -- nf-md-language_go
    cargo = "󱘗", -- nf-md-language_rust
    rustc = "󱘗",
    kubectl = "󱃾", -- nf-md-kubernetes
    k3s = "󱃾",
    helm = "󱃾",
    terraform = "󱁢", -- nf-md-terraform
    tofu = "󱁢",
    ls = "󰉖", -- nf-md-folder_outline
    eza = "󰉖",
    bash = "󱆃", -- nf-md-bash
    sh = "󱆃",
    zsh = "󱆃",
    fish = "󱆃",
    systemctl = "󰒓", -- nf-md-cog
    journalctl = "󰒓",
  },
  plain = {
    git = "gi", gh = "gh", hub = "gh",
    nix = "nx", ["nixos-rebuild"] = "nx", ["nix-shell"] = "nx", ["nix-build"] = "nx", ["nix-env"] = "nx",
    docker = "dk", podman = "dk",
    make = "mk", cmake = "mk", ninja = "mk",
    curl = "cu", wget = "cu",
    ssh = "ss", scp = "ss", sftp = "ss", mosh = "ss", rsync = "ss",
    python = "py", python3 = "py", pip = "py", pip3 = "py",
    node = "js", npm = "js", pnpm = "js", yarn = "js", bun = "js", npx = "js",
    go = "go", cargo = "rs", rustc = "rs",
    kubectl = "k8", k3s = "k8", helm = "k8",
    terraform = "tf", tofu = "tf",
    ls = "ls", eza = "ls",
    bash = "sh", sh = "sh", zsh = "sh", fish = "sh",
    systemctl = "sy", journalctl = "sy",
  },
}

--- The sign text for a program badge: the first allowlisted command's glyph,
--- else the generic terminal glyph. A trail like `cd && git` resolves to the
--- git glyph, never `cd`.
local function program_sign(b)
  local nerd = require("harness").config.nerd_font
  local progs = PROGRAM_GLYPHS[nerd and "nerd" or "plain"]
  for _, name in ipairs(b.progs or {}) do
    local glyph = progs[name]
    if glyph then
      return glyph
    end
  end
  return glyphs().program
end

-- The two-cell sign for a badge: the glyph plus, where it still fits and
-- carries meaning, one mnemonic cell.
local function sign_text(b)
  if b.kind == "program" then
    return program_sign(b)
  end
  local base = glyphs()[b.kind == "exit" and ("exit_" .. exit_kind(b.n)) or b.kind]
  if not base then
    return nil
  end
  if b.kind == "denied" then
    local n = b.n
    if n and n > 1 and n <= 9 then
      return base .. tostring(n)
    end
  end
  return base
end

-- The sign column draws its own background (SignColumn); a badge glyph must
-- tint only its foreground, never carry a Diagnostic/Comment background into
-- the gutter. Three Yap groups pull the semantic foreground (error / warn /
-- muted) while leaving the background to the sign column, so the badge cell
-- reads as part of the gutter rather than a raised chip.
local function attr(group, key)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
  if ok and hl and hl[key] then
    return hl[key]
  end
end

local function define_badge_hl()
  vim.api.nvim_set_hl(0, "YapBadgeError", { fg = attr("DiagnosticError", "fg") })
  vim.api.nvim_set_hl(0, "YapBadgeWarn", { fg = attr("DiagnosticWarn", "fg") })
  vim.api.nvim_set_hl(0, "YapBadgeComment", { fg = attr("Comment", "fg") })
end

define_badge_hl()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapBadgeHl", { clear = true }),
  callback = define_badge_hl,
})

local ns = vim.api.nvim_create_namespace("yap.badge.sign")
local badges = {} -- buf -> { signs = extmark id -> "text\0hl" }

--- Re-sync every unit's sign-column badge. Called by fold.reconcile before the
--- per-window projection. Recomputed on every call — tool units binary-search the
--- event lists and the frontmatter block scans the short event list — but
--- written only when the value changes, keeping the C round-trips off the
--- streaming critical path. A unit with no badge clears any prior sign.
function M.sync(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local s = badges[buf]
  if not s then
    s = { signs = {} }
    badges[buf] = s
  end
  local p = parse(buf)
  -- Live badge extmarks by start line (invalidated marks are skipped). One
  -- unit starts per line — a heading line is never a region line — so the
  -- row alone identifies the unit's mark.
  local at = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})) do
    at[mark[2] + 1] = mark[1]
  end
  for _, u in ipairs(structure.units(p)) do
    local win = resolve(p, u.kind, u.start, u.finish, buf)
    local text = win and sign_text(win) or ""
    local hl = win and win.hl or nil
    local key = text .. "\0" .. (hl or "")
    local id = at[u.start]
    if id or text ~= "" then
      if not id then
        id = vim.api.nvim_buf_set_extmark(buf, ns, u.start - 1, 0, {
          end_row = u.start - 1,
          end_col = 1,
          right_gravity = true,
          end_right_gravity = false,
          invalidate = true,
          undo_restore = true,
        })
      end
      if s.signs[id] ~= key then
        vim.api.nvim_buf_set_extmark(buf, ns, u.start - 1, 0, {
          id = id,
          sign_text = text,
          sign_hl_group = hl,
        })
        s.signs[id] = key
      end
    end
  end
end

--- The sign-column badge for a span: `{ text, hl }`, or nil when the span has
--- none. The structural kind is detected from the first line; this is the
--- read API for tests, while the live column is driven by sync().
function M.sign(buf, start, finish)
  local p = parse(buf)
  local first = vim.api.nvim_buf_get_lines(buf, start - 1, start, false)[1] or ""
  local kind
  if first:match("^%-%-%-%s*$") then
    kind = "message:frontmatter"
  elseif first:match(TOOL_OPEN) then
    kind = "region:tool"
  elseif first:match("^<!%-%-.*yap:(%a+)") then
    -- A yap:event marker that folds as its own note region keys off the event
    -- type, not the generic "yap: event" spelling. session_prelude's region
    -- kind is shortened to "prelude"; the other notes share their type name.
    local typ = first:match('"type":%s*"([%a_]+)"')
    if typ == "session_prelude" then
      kind = "region:prelude"
    elseif typ == "tool_output_cleared" or typ == "turn_stopped" or typ == "session_forked" or typ == "turn_reading" then
      kind = "region:" .. typ
    else
      kind = "region:" .. (first:match("yap:(%a+)") or "comment")
    end
  else
    kind = "message:" .. (first:match(HEAD) or "?")
  end
  local b = resolve(p, kind, start, finish, buf)
  if not b then
    return nil
  end
  return { text = sign_text(b), hl = b.hl }
end

--- Drop a buffer's badge state (BufWipeout), releasing the entry sooner.
function M.clear(buf)
  badges[buf] = nil
end

M.guard_candidates = guard_candidates -- fold.text reads the tool decision time
M.reading = answer_reading -- fold.text reads an answer's turn reading
M.reading_hl = reading_hl -- fold.text colors the context fill

vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("YapBadges", { clear = true }),
  callback = function(args)
    M.clear(args.buf)
  end,
})

return M
