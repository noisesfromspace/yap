# Design rules

### Conversation document and persistence

#### R-buffer-only-state — The buffer is the only conversation state

Neither the Lua side nor the Go binary may keep message state between turns — the one
sanctioned exception is the validated native-replay cache (R-prompt-cache), which is a
cache, never conversation state.

An explicit `![FILE: name](file:///...)` reference in a user message is an image
attachment: on send, standalone absolute PNG/JPEG paths in user messages are imported
into the session's `assets/` folder and replaced with that reference (typed paths too;
only matching user lines change). Removing the reference removes the attachment;
missing/invalid assets fail the send. `assets/` travels with the session, so a session
is self-contained on another machine.

Why: branching by deletion, prefill by editing, and undo-tree navigation only work if
the buffer is the single source of truth.

#### R-markers-not-sent — `<!-- yap:* -->` marker regions are never sent as buffer text

The parser skips them (thinking, error, model, event, yap:ui) or flattens them (yap:tool
becomes plain assistant transcript text naming the tool, its JSON arguments and result —
the raw region text is still never sent). Why: thinking or display payloads re-sent to
the API pollute or break the conversation. (Bug of record: the first error comment WAS
sent back as assistant content.)

Regions close on a `-->` line (`] -->` for event bundles); both parsers tolerate
trailing whitespace. The binary
neutralizes any `-->` inside a comment region to `-- >` (or `--\u003e` for
comment-embedded JSON), backslash-escapes a bare `# @role` heading inside a comment,
escapes a tool-result line starting with a yap marker opener as `\<!-- yap:…`, and
escapes `\<style>` / `\<script>` open tags, so character-based markdown renderers show
the literal text and the line-start-anchored parser never matches. Assistant prose outside
fences neutralizes every parser-recognized multiline yap-comment opener, including legacy
noncanonical spacing and prefixes. Go's writer and parser share that matcher; shared
fixtures keep Lua's reader consistent. Marker syntax inside a code fence is literal
message text; only the structural parser classifies removable marker lines.

#### R-session-events — Record meaningful boundaries without changing the request

Dated `yap:event` lines are display-only. A tool's guard decisions, duration, outcome and
a bash call's program trail (the command names it runs, and whether any is reached
through sudo/doas) sit inside the tool region, between the result and the closer, so they
fold with it and badge the sign column once the tool has finished. Each keys to the
tool's start line. Multiple events from one tool share one `yap:events` marker containing
an ordered JSON array: `<!-- yap:events [` on the first line, one compact event
object per line indented two spaces (comma-separated), then `] -->` on its own line.
A lone event still uses a one-line `yap:event`. Readers also accept old one-line
bundles. Tool metadata begins at the first event marker, so incremental parsing,
result clearing and history flattening exclude the whole bundle from the result body.
Both forms are readable in saved sessions and survive clearing the result. Auto-approval is recorded
per decision, not per mode toggle.
Trailing tool-event markers from older sessions are not supported.

A reopened session records its first send. Between-turn model and cwd changes compare
against the previous dispatch, including a model switch that took effect mid-turn.
Selecting a model or viewing a saved transcript adds no event; only a dispatch
authorized by a cost override carries that override. Those changes are grouped into one
`session_prelude` marker (one line, one timestamp); the fork marker belongs to the
child; a clear marker counts results actually replaced. The prelude marker folds as its
own display region in the collapsed views (levels 1 and 2), so it is out of the way
unless the reader opens everything (level 3); its fold label carries the recorded
summary.

#### R-single-reader — One structural parser per runtime

`harness.model.structure` (Lua) and `agent/document` (Go) are the two readers of the
session markdown — one per runtime, never two in the same language.

The Lua parser does the fence-, comment- and marker-aware forward pass (incrementally
for a streaming append), and every *editor* consumer derives from that one result:
`tool_regions()` for `:YapClear`, `headings` for `:YapCompact`'s history delete, running
fork boundaries, message navigation and `trailing_role`, `role_body()` for picker labels,
`open_tail()` for the end-of-turn repair.

The *send* conversion — marker stripping, tool flattening, adjacent-role merging and
empty-drop (R-markers-not-sent, R-role-alternation) — belongs to Go's
`agent/document.Messages`, served over the `yap/messages` request;
`harness.model.document.messages()` is a query, not an implementation, and returns nil
when no server is attached. The shared fixtures (`tests/transcript_cases.json`,
`tests/fence_cases.json`) lock the two together: never add a second line-level matcher
for document structure — extend that runtime's parser and extend the fixtures.

A tool region ends at its own closer. A `# @role` line inside a *closed* region is
content; an *unclosed* region is bounded at its first inner heading, and a second opener
while a region is open means the first was never closed — both reset the boundary at the
next real message.

#### R-language-intelligence — Language features live in Go, editor structure in Lua

The `yap lsp` server (agent/lsp) owns completion, diagnostics and code actions, plus the
Go-owned frontmatter field inventory and the provider/model/tool catalogs those features
draw on. The Lua harness owns only the plumbing: starting the client, attaching it to
`b:yap` session buffers and the per-session scratch notes,
never ordinary Markdown, and sending editor context (streaming state) over `yap/context`.
Folding, text objects, navigation, the message overview (`symbols()`) and their
synchronous structural parse stay in Lua; the server is optional and its failure must
not affect editing.

Feature logic must not creep into Lua: no completion or diagnostic rules, no second
frontmatter field list, no re-implementation of document structure or message conversion
(those are Go's, per R-single-reader).

#### R-pre-heading-ignored — Lines before the first heading are ignored

The session header lives there. `document.Messages`'s flush must clear the accumulator
when no role is set. (Bug of record: pre-heading text was prepended to the first message
until this was fixed.)

#### R-role-alternation — Adjacent same-role messages are merged on send; empty messages dropped

Why: providers require role alternation.

#### R-request-context-tail — Transient per-send context is appended to the trailing user message

No built-in context providers run on send. Plugins may register a request-only provider
through `harness.model.context`; its output is evaluated at send time and appended to
the most recent user message, never stored in the buffer. A changing tail can break
cross-turn prefix reuse because it is absent from the stored transcript
(R-prompt-cache). Context-bearing sends invalidate and bypass cross-turn native replay:
request-only tails must not survive into later sends. This conservatively costs a cold
prefix rather than replaying invisible, stale context. The `# About Yap` boilerplate is
the first system message of every
turn, independent of `agents_file` and never written into the session file. Its session-files
section reports runtime paths and storage semantics; scratch workflow and deliverable
conventions belong in the configured `agents_file`, not the built-in prompt.

#### R-compaction-anchor — A `yap:compact` region bounds the request, never the file

A `yap:compact` marker region is the cut point between superseded history and the live
tail: the buffer and session file keep everything, only the request shrinks. At send time
`document.Messages` drops the user/assistant history above the marker (system messages
survive) and keeps scanning below it — the summary that follows is an ordinary
`# @assistant` turn, never the marker's body. The region is display-only — a gutter badge
and a fold, never buffer text (R-markers-not-sent) — and Go-owned on send
(R-single-reader).

The marker is inserted only by `:YapCompact`'s "Keep history" choice, never
automatically: a manual compact summarizes the history, and keeping it marks a cut point
so the old text stays readable while the next request stays bounded. A blank line on
each side keeps the compact fold separate from the kept history and summary. The marker changes
the flattened prefix, so the next turn starts cold and later turns reuse the marker +
tail prefix (R-prompt-cache). Automatic context management is `:YapClear`-based, not
summary-based (R-auto-clear).

#### R-auto-clear — Automatic context management clears tool output, never summarizes

The automatic budget mechanism is `auto_clear`, and it only ever runs `:YapClear`: after
a turn whose provider-reported context (`context_prompt`) outgrew the budget
(`budget_tokens` capped at `budget_ratio` of the catalog `context_window`, when known),
the next event-loop tick replaces old tool-result bodies with an audit-log
pointer. There is no model call and no prompt, so the trigger can never interrupt a turn
or spend tokens summarising, and `:YapCompact` stays manual for the summary path. Tool
result bodies are the largest, cheapest shrink in a tool-heavy session, and a clear
invalidates native history (R-prompt-cache) exactly like a manual `:YapClear` — the next
turn starts cold only when a clear actually ran, then every later turn reuses the much
shorter history.

#### R-prompt-cache — Request construction must account for cross-turn cache reuse

Provider cache policy lives in `agent/llm/goai/cache.go`: system-message placement,
cache TTL and session affinity. The turn loop supplies an opaque session key, not
provider settings. HTTP observation stays in `cache_audit.go` and must not alter
requests or responses. Session-specific options must not mutate shared configuration.

Every choice that shapes the request bytes — message flattening, marker stripping, the
system prefix, the tools array, the trailing context — also determines which prefix the
provider can reuse from an earlier turn. A change that is cheap to write can silently
re-bill the whole history: re-flattening tool regions as text, dropping thinking
regions, or appending a changing tail all move the divergence point to the previous
assistant message. Before changing request construction, name the effect on prefix
stability and verify it against the cache metrics (`cache_read`/`cache_write`, per
`usage` step): caching is the dominant input-cost lever, and a regression shows up only
as higher spend, not as a test failure.

ChatGPT token-sharing requests send a stable, opaque session identifier in the
`session-id` header, alongside `thread-id`, `x-client-request-id` and the body
`prompt_cache_key`. The body key alone does not establish ChatGPT cache affinity.
API-key requests do not receive these ChatGPT headers; one-shot sends without a
session omit them. Neither a header nor a body key guarantees a cache hit.
See [OpenCode's matching fix](https://github.com/anomalyco/opencode/pull/53767)
and its [live verification](https://github.com/anomalyco/opencode/issues/53765).

Generation errors are retried only before the provider has emitted output. A failed or
cancelled turn clears native history, so the next turn starts cold rather than replaying
a prefix across a failed attempt. A stop keeps its partial answer as history; only a
hard stop (the second <C-c>) within the first ten seconds of the send discards the
partial and restores the sent prompt, and a failure excludes the incomplete output from
the next request (the error
marker poisons the assistant block it follows).

The cross-turn replay is an in-memory cache in the serve process (`agent/turn`
`NativeHistory`): reasoning ciphertext is the one thing the markdown cannot reconstruct,
so losing it on restart costs a cold turn. A hit replays the provider's own items and
converts only the new tail, and only while the flattened input, the re-parsed transcript
output and the visible transcript (thinking included) all still agree with the cached
turn. Any miss — edited assistant prose, tool result or thinking block, `:YapClear`,
`:YapCompact`, a new anchor, a fork, a model switch, a mid-turn switch, a restart —
falls back to the flattening path, and the buffer stays fully editable: an edit to any
visible part takes effect on the next send (R-buffer-only-state).

#### R-cost-guard — Every send path goes through the pre-send cost guard, and a subagent is never blocked

`stream.send()` is the single funnel for a turn: the send key, a queued `# @queue`, a
`# @steer`, and a subagent's first turn all reach it. The cost guard
(`lua/harness/client/costguard.lua`) is called from there, so a turn that would cost
at least `config.price_guard.max_usd` spends nothing until a human agrees.
Approval resumes the originating send operation after any scratch rollback, rather than
sending the old conversation. A stopped, superseded or edited scratch dispatch cannot
resume from a stale confirmation; a successful dispatch consumes its task exactly once.

Two consequences that are easy to break by accident:

- **Never block a subagent.** A child has nobody to answer the confirmation, so it
  proceeds without asking; a hung child is worse than an unguarded one.
  `check(..., unattended)` takes the flag; keep it true for `fm.subagent_parent`.
- **Never nag twice.** "Send anyway" approves that model for the rest of the session
  (`vim.b[buf].yap_cost_approved`), so a repeated expensive turn does not ask again. The
  approval dies with the buffer, and it is keyed by combo, so reopening or switching
  model re-arms the guard — which is the point: the accident being guarded against is a
  switch.

Two bounded one-shot `yap send` routes bypass the guard: session titling
(`describe.lua`) and `:YapEval!` (`eval.lua`). Both send one tool-less request with no
history, so they carry no re-billing risk; a new model route must either call the guard
or be justified here as an equally bounded one-shot. The estimate (context × 2 steps at
the uncached input rate) errs high and is never an accounting figure — the audit's
`usage` lines are. No price in the catalog means no guard.

#### R-blank-lines — Exactly one blank line between messages, enforced locally at every write

Structural appends (headings, error markers) go through `append_lines()`, which trims
trailing blanks and prepends exactly one blank line itself — never append a heading with
`append_text()`. Before the append-only send starts, standalone image paths in user
messages are replaced locally by durable references; other *message* lines are never
rewritten (frontmatter `updated_at`/`description` is updated in place). Binary-emitted
regions self-terminate with exactly one blank line; a `pad()` in the agent loop bridges
heading → first message and streamed text → first tool header. There is no buffer-wide
normalize pass: what gets sent is visible before the request starts.

A successful turn appends an empty `# @user` after its assistant reply; a stop does the
same while keeping the partial. A hard stop within the first ten seconds of the send
instead removes the incomplete reply and restores the sent prompt; a failure keeps the
partial plus an error marker as a visible record, opens a fresh prompt, and excludes
both from the next request. A rejected pre-flight send starts no turn and does not
change the turn status (a titling request may still refresh the `description` first).

A settled turn sets exactly one terminal disposition until the next send: `awaiting`
(success), `stopped` (cancel), or `errors` (failure). The picker, rollup and winbar all
derive from that one fact (`picker.state()`), so a turn cannot read differently in two
places. `stopped` is session-local — only the display-only `turn_stopped` event line is
persisted — so reopening reads a cancelled turn as an unsent prompt.

Why: readable diffs, stable folds, gptel-like staticness.

#### R-session-is-file — Sessions are a small file set; file operations are the session operations

The file is created at buffer creation, so a fresh session is file-backed before the
first reply. Saves follow every turn exit, including errors and a cancelled stop(), and
go through `:write!` (not `writefile()`): the buffer owns the file, so `:w`, mtime
bookkeeping and E13 behave normally. Renames refuse an existing destination and restore
the original buffer identity without deleting either file. A new transcript is written
before the old path is removed; an already-written `:saveas` copy is still a collision.

The first stop finishes the current model response and its tool calls without cancelling
them, then stops before another model step; the serve backend survives. A second stop
while that work runs terminates the backend and its tracked tool processes, finishing
the turn as cancelled and starting a new backend on the next send. While a stop is
pending the winbar keeps its spinner and shows the stopped icon just before it in the
gutter, like the steer icon. Delegation cancellation remains latched for the rest of the
stopped turn, including queued calls that have not started; only a new turn resets it.

The markdown file is the only serialization of the history, but a session is a small set
of sidecar files: the audit log (R-audit-log), the scratch notes file, and the `assets/`
folder. Scratch defaults to the session cache, including one-off authored helpers,
repro scripts, downloads and build output. Retain attachments and useful deliverables
or evidence in `assets/`; promote HTML with its local dependencies and working
references. Return actual absolute paths to retained files. There is no third store.
No automatic age- or size-based cache cleanup runs.
`:YapDelete` removes the cache when it can safely delete the unshared data directory
within the sessions root.
Sidecars sit beside the transcript inside the sessions root, or in the frontmatter
`data_dir` for a transcript kept outside it. A session's directory is its identity:
`:file` and `:saveas` do not move its sidecars or re-root its saves. Forking copies the
transcript, audit log and assets into a new directory.

Why: no second serialization format to keep in sync. Ordinary session buffers are listed
and keep their real markdown filenames, so native buffer navigation works; subagents
(`b:yap_agent`) stay unlisted until their transcript is displayed in a window,
then remain listed when hidden, including when their parent closes. Live tail
buffers stay unlisted (subagents also out of the winbar overview), and a tool tail opens with live(). The transcript filename is the only
permanent title: it outranks the generated description in every view, and the
description is regenerated after each successful turn.

Child sessions keep a bold `SUBAGENT` winbar label in active and inactive windows,
including narrow splits. When space permits, the overview island shows the
child's generated word in bold, without a parent id or a second id chip.
New children use their parent's directory name followed by a short word from
`data/subagent-names.txt` (for example `25-002-waffle`) as directory names.
The island shows only `waffle`, supplying a handle for native commands such as `:bd waffle`.
Allocation selects its starting word with OS-backed randomness, independent of
Lua's global random seed, avoids words already present in buffer paths across
projects, and atomically reserves a fresh directory, never overwriting saved sessions.
After exhausting the pool, allocation appends a number. The model-supplied
agent role stays separate from this handle. Ordinary sessions retain their
standard directory ids; older child directories are not renamed.
A virtual reminder above the
trailing user heading says that replying continues the child, not the caller. Both
cues derive from the parent link, survive reopening, and never enter saved or sent
text. A standalone agent role without a parent link gets neither cue. Sending stays
unblocked.

`sessions(scope)` is the session picker: `"cwd"` (the default) lists the current
project's sessions, `"all"` every session under the root (suffixing the project when the
list spans more than one). The picker is a flat conversation history: forks remain
independent entries; delegated sessions with a parent link stay hidden whether open,
closed or orphaned. Standalone agent roles are ordinary conversations. Child
transcripts remain accessible through their parent's tool results and by file path.
Rows show title and relative age, with no live status, elapsed time, turn counts or
subagent counts. They sort by last activity (`updated_at`, then `created_at`, then
file mtime), using path order to break ties, independent of buffer state. Board owns
live supervision. A
blank session is listed while loaded and hidden once unloaded unless it has a prompt, a
completed turn, a description or a renamed transcript; `kind: eval` records stay hidden
even while loaded, but open by file path.

#### R-data-paths — Data directories resolve against the real home directory, never the project

`sessions_dir` defaults to the XDG config home
(`$XDG_CONFIG_HOME/yap/...`, falling back to `~/.config/yap/...`) and accepts a leading
`~` (resolved against the real home directory — `$HOME` when it is a non-empty absolute
path, else the passwd entry) or an absolute path; relative paths are refused. The other
data settings (`agents_file`, `templates_dir`, `skills_dir`) resolve the same way in
`setup()`, so no configured data path is ever resolved against the project directory.
Why: an unset, empty, or relative `$HOME` must never make yap write its data folder into
the project directory (`vim.fn.expand("~")` silently falls back to cwd in those cases).

#### R-frontmatter — The model state is durable YAML frontmatter; everything else is ephemeral

The frontmatter holds `provider`/`model` (the combo to resume with),
`previous` (the combos used, each stamped with its last-used timestamp),
`created_at`/`updated_at` (creation and last-completed-turn times, in UTC),
`turns` (completed replies, stamped on save for the picker),
and `tools` (the per-session allowlist: absent means unrestricted — every tool including
runtime-discovered MCP tools; list names to restrict). A child session gets the nonempty
tool list selected on each `subagent` call. Every selected name must belong to the calling
turn's effective allowlist when that turn is restricted; delegation cannot grant
`subagent`. The backend rejects invalid delegations before requesting a child, including
in parallel rounds. The frontend also checks the live parent allowlist before creating
the child. The child still uses the normal approval guard and sandbox.

It also holds `description` — the generated summary in session views, refreshed after
each successful turn and never a title (renaming the transcript is the only permanent
title) — plus `agent`, `data_dir` (the sidecar directory, and the `cache_dir` that
mirrors it under the XDG cache home for regenerable scratch), `forked_from`,
`subagent_parent`, and, for one-shot
eval records, `kind` and `eval_status` (`kind: eval` marks the transcript for picker and
overview exclusion; `eval_status` records whether its output was applied).

Sessions must initialize `yap_data_dir` before accessing sidecars. Portable transcripts
must record `data_dir`; a missing value is not inferred from the transcript's location.
Reject external provider/model transcripts missing it before adoption, with repair
guidance, so invalid records cannot leave partially initialized session state.

yap writes the model fields only on `:Yap` and change_model() — never during a send, so
the append-only rule holds (R-blank-lines) — and stamps `updated_at` only when a turn
completes (it means "last activity", so the picker's recency order is stable across
open/close); `turns` is stamped on every save.
Token/cost totals are deliberately NOT frontmatter: the since-opened counter lives in
per-buffer memory for the winbar and resets on reopen, while the all-time total is
re-derived from the audit log on open (and a fork restarts it).

#### R-templates-skills — Templates and skills are plain markdown files inserted into the buffer

`templates_dir` files append as a `# @user` message: a body with no leading heading is
wrapped automatically; a leading `# @role` heading (including `# @user`) is used as-is,
and append_message reuses the trailing heading when it already has that role, so a
`# @user` heading never duplicates. A plain template insert sends immediately; a
mid-turn insert steers. `skills_dir` files merge into the `# @system` message and so
carry no `# @user`/`# @assistant` headings of their own (except an agent skill that
quotes the message format). A skill's optional frontmatter may carry `description:` for
the skills intro (`skills_intro_lines`) and is stripped on insert. Nothing else is
auto-loaded: the name-and-description list is injected request-only through the About
Yap prefix, never the buffer.

Why: the buffer stays the only state (R-buffer-only-state), and templates and skills are
just text, so one insert command covers compaction, snippets and skills.

#### R-scratch-sections — Scratch sections are parsed from the live `notes.md` buffer, never re-read from the saved file during dispatch

`# @steer` and `# @queue` each hold one message, and `<C-s>` acts on the section under
the cursor.

In steer while running it submits a replaceable instruction for the next model boundary;
if the turn ends first the draft remains and can be sent as the next message while idle
(a submitted steer that never lands moves into the session's `# @user` prompt instead).
In queue while idle it sends the whole body; while running it authorizes one follow-up
after successful completion, using the live text at that time — typing in queue never
schedules a send. Clearing the body retracts an authorized queue; stopping or failing
the turn does not send it.

Only those two headings delimit sections: any other `# @...` line is ordinary content.
Editing or removing a pending steer updates/cancels it in the backend. A pending model
change and a pending steer supersede only updates of their own kind; neither evicts the
other. Consumed bodies
are removed and saved with a blank line under the heading; unsent edits still need
`:write` and prompt on exit. Inline virtual text shows each section's state (uncommitted
/ pending / scheduled) without modifying the file.

#### R-eval — A selection can be replaced (or content generated) by a one-shot, no-tools model call

`:YapEval!` sends the selected lines to `model_groups.flash` through the one-shot
`yap send` path (`tools: []`, so the model cannot call tools or touch other files) and
replaces the selection with the response; it never runs a tool loop or a serve process.
Each invocation also creates a timestamp-named session file in its own numbered session
directory, with `kind: eval`, the captured request, reply (or error) and `eval_status`
(`running`, `applied`, `failed`, `source_changed`, `source_closed`), reopenable as a
session but hidden from the picker and overview.

`<!-- yap:* -->` markers and leading/trailing blank lines are stripped from the
response. In a session buffer the replacement is wrapped as a single `# @assistant`
message (a selection of turns collapses to a summary, like compaction scoped to a
range); in any other buffer it is plain text (refactor a function in place). It is an
ordinary, undoable buffer edit, applied only when the selected lines are unchanged since
the call started, and with no range the output is inserted at the cursor instead. A
selection with no instruction gets a default instruction (the selection is the input, so
a visual-mode `:YapEval!` never prompts) while generate mode prompts.
`model_groups.flash` defaults to `deepseek/deepseek-flash`; set it to `""` to use
`model_groups.agent` and disable session titles.

Why: an eval is a one-shot filter (`!`-semantics), not a conversation in the source
buffer, and its separate file keeps the request and answer recoverable without adding it
to normal session supervision. Plain `:YapEval` is the interactive counterpart: it opens
a regular session (default system prompt, tools, listed in sessions()) on
`model_groups.agent` with the selection quoted as context, and never edits the source
buffer.

### Backend and wire protocol

#### R-plain-text-only — Buffer content is plain text and yap markers only

The payload of every `text` frame — and therefore everything written into a session
buffer — is plain markdown plus yap markers: no ANSI, no padding, no rendering. Why:
markdown rendering is the user's ft=markdown setup; cell-based TUIs break Neovim
yanking.

#### R-goai-adapter — Providers go through the GoAI SDK behind Yap's own adapter

Native OpenAI (Responses API), Anthropic, Google/Gemini and DeepSeek, plus any
OpenAI-compatible /chat/completions endpoint (Moonshot/Kimi, OpenRouter, z.ai, local
servers) via the compat provider. The binary is pure Go (no cgo), built `CGO_ENABLED=0`,
and the GoAI SDK sits behind Yap's own `agent/llm` surface. The buffer-level contract is
unchanged — text and yap markers — but carried as framed records on a single channel
(R-framed-stream).

#### R-retry-one-layer — One retry schedule, in the adapter, before any chunk is read

Retries run inside the provider adapter (`agent/llm/goai`) through the SDK's own loop:
`WithMaxRetries` plus `WithRetryObserver`, which wraps only the call that opens the
stream. That placement is the safety property, not an implementation detail — a retried
attempt is discarded before a single chunk is consumed, so it can never duplicate or
reorder text the document already holds. The agent loop never retries a step: a failure
after the first chunk is final, and R-error-surface records the partial reply and the
marker that keeps it out of the next request.

Why: two schedules multiply (each turn becomes retries × retries), and the inner one is
strictly better — jittered backoff, `Retry-After`/`Retry-After-ms`, and transport
failures (reset, DNS, timeout) that a status-code predicate alone never matches.
Backoff and attempt count are deliberately not configurable: a second knob only lets a
user recreate the multiplication.

A 429 means rate limiting *or* exhausted credit, and only the first is fixed by waiting,
so the adapter clears the retry flag on a quota error — matched on the response body,
because the status alone cannot tell them apart — and it fails fast as
`CodeOutOfCredit`. Each retry emits a `retry` event (attempt, of, delay_ms) into the
audit log and the winbar backoff icon, since seconds of silence read as a hang.

#### R-framed-stream — Lua and the agent talk over one framed, versioned, typed record stream

Under `yap serve`, stdout is the single Go→Lua channel: every record is one JSON Lines
object with a `type` field. stderr carries process logs only; stdin carries the Lua→Go
records (the `turn` request plus the typed replies and injections). The one-shot
`yap send` is the exception: its frames stay on stderr and its plain content goes to
stdout (R-eval).

One ordered channel makes completion total: the terminal `turn_complete` record arrives
only after every preceding `text`/`event`/`tool_output`/`progress` record, so there is
no cross-pipe completion barrier and no reserved byte. This is a typed event stream, not
JSON-RPC — one request yielding a long stream of records and one terminal record. What
is worth borrowing is borrowed: a `v` version on `turn`/`turn_complete` (the backend
rejects an unsupported version; the frontend sends `v: 1`), structured
`{code,message,data}` errors on the terminal record, and `id` correlation for
`approval_request`/`approval_result` and `subagent_request`/`subagent_result`. Why: the
firehose is the product, and one ordered channel gives total completion without an
envelope that does not fit.

The protocol reference — channels, both directions' record shapes, the error codes —
lives in `agent/wire/doc.go` and `agent/wire/frames.go`. Change the code and those docs
together.

### Tools and audit trail

#### R-tool-region — One buffer region = one tool call+result pair

A yap:tool region holds the call (a JSON header: one line when it fits, otherwise
pretty-printed inside the marker) and the result text together, plus, before the closer,
the tool's display-only events (guard decisions, duration, outcome); parsing folds those
events with the region but never flattens them into the result text. Deleting or editing
the region edits that transcript directly, so persisted history never carries native
tool_calls/tool messages.

Read results use a language-tagged fence detected from `file_path` (or the deprecated
`path` alias), ignoring a trailing line-range selector. Unknown extensions keep a plain
fence. The fenced result is identical in native tool output and the transcript.

Parallel calls expose their full headers before dispatch, including each subagent's
instructions. Their results fill those same regions independently; completion order
never changes transcript order (R-async-stream).

Result content policy: edit/write tools return short confirmations, read-like tools
truncated content; pretty payloads (diffs) go in parse-excluded yap:ui subsections.
write/edit headers are slimmed at emission time (`[N lines]` for content,
`[N edits, +A/-B lines]` for edits), because the header is what the model sees flattened
into its history and the yap:ui diff and the file on disk already show the rest; full
arguments are in the audit log. Content-bearing results are fenced with a backtick run
one longer than any run inside the result, and the same fenced string is replayed to the
model across turns.

#### R-mcp — MCP tools are runtime-discovered, never files in agent/tools/

The compiled tools stay thin native Go functions, one file per tool. MCP is the escape
hatch for tools behind an external server: configured servers are dialed with the
official `modelcontextprotocol/go-sdk`, their tools registered through
`tools.RegisterRaw` as `mcp_<server>_<tool>`, and a `lazy` server exposes a single
loader tool until its definitions are needed.

Session allowlists match exact tool names. An MCP loader name is not a server-wide or
prefix grant. An explicitly permitted lazy tool may activate its server when called,
but activation does not expand the session's permissions. HTTP clients bind configured
headers to the endpoint's origin and reject redirects changing scheme, hostname or
effective port, before sending the redirected request. Same-origin redirects retain
the headers and the standard redirect limit.

MCP calls pass through the same static gate as every tool (`tools.Match` in `callTool`).
The optional protected-destination guard inspects MCP argument string values; otherwise
no rules are declared for MCP tools by default, so their reach is whatever the server and
its credentials permit until a rule is added. A server may still gate its own side effects: its MCP elicitation
request is routed through the same human Run/Deny the guard gate uses (`agent/mcp`
installs an `ElicitationHandler` calling `wire.RequestApproval`), so a server that
prompts (ssh-mcp's destructive commands) parks the turn for the human, and the model can
never answer for it.

Locally launched stdio servers receive a per-server session-cache TMPDIR, without
changing the backend environment. Recognized upstream Playwright launches also get
an absolute output directory and absolute result paths unless explicitly configured.
Explicit filenames must still target the cache with absolute paths. HTTP/shared
servers receive no host output settings, and custom wrappers are not guessed to
accept Playwright flags. Runtime paths participate in connection identity, so moving
a session cache restarts its local servers. Typed resource-link URIs are preserved
as server references with export/import guidance; arbitrary prose paths are never
rewritten and binary media is not automatically imported.

#### R-compiled-tools — Tools are compiled-in Go files, one per file in agent/tools/

Each file self-registers via init(); adding a tool = adding a file and recompiling.
Tools are Go code, not config files and not external executable plugins, though a tool
may spawn subprocesses. MCP tools are not files here (R-mcp), so the directory stays one
file per callable tool. The `sessions` tool lists and searches OTHER saved sessions
under the sessions root the frontend sends with each turn (`sessions_dir`), and reuses
`document.Parse` (R-single-reader) rather than adding a second line scanner. Explicit
reads may open external transcripts and use the same secret-path approval as `read`.
Search matches a Go regex against parsed user/assistant prose, never tool output,
thinking or system instructions. It defaults to the frontend's current project;
explicit `path` scopes a project/session or widens to the sessions root. Results
are newest-first, bounded to 5 sessions by default (max 20) and 3 snippets per
session, with 1-based message numbers and source heading lines for targeted reads.
Read defaults to 7 messages (max 50), supports a centered `around` message or
`start`/`count` paging, and only emits an outline when `outline_only` is requested
(default 50 entries, also paged with `start`/`count`).
System bodies and outline previews require `include_system`. Raw tool details stay
available through file reads. Historical content is evidence, not live instructions.

History retrieval is prompted when earlier decisions or missing conversational
context matter, not on every task. Subagents start without parent history: callers
brief them on relevant constraints and grant `sessions` when further retrieval is
needed. No history is automatically injected and no background memory calls run.

bash runs inside a bubblewrap (bwrap) sandbox on Linux (agent/safety/sandbox.go): the
filesystem is bind-mounted read-only, an allowlist (the project, the session
assets/cache dirs, the XDG cache home and off-XDG tool caches, plus
`sandbox.allow_write`) is re-mounted writable, and secret directories are shadowed
with empty mounts. The project writable anchor is the trusted frontend cwd, falling
back to the backend process cwd when none was supplied. The model's bash `cwd` selects
only the execution directory; it never adds writable authority. Session and cache
directories use the same actual absolute paths
on the host and in the sandbox. `TMPDIR` is `<cache_dir>/tmp` for cross-call files;
`/tmp` is private per-call scratch in sandboxed bash. File tools use literal paths,
with no `/tmp` translation. A write outside the allowlist
fails with EROFS; when bash output contains "Read-only file system" the guard says "bash
hit read-only filesystem; rerun unsandboxed" — approve to re-run the command
unsandboxed, deny to keep the failure. `write` and `edit` are bounded by an
outside-writable pre-run gate ("write target outside allowed write paths (pre-run)", and
the edit equivalent) over the sandbox's project/assets/cache/`allow_write` list plus
scratch temp dirs. Authorization resolves symlinks component by component, including
dangling targets and symlinks before `..`; resolution errors require approval rather
than granting access. File operations preserve those path semantics, and write creates
parents only for the resolved destination. This does not make authorization and file
opening atomic against concurrent filesystem changes. `read` is deliberately not bounded.

Bash subprocesses, both sandboxed and approved unsandboxed, receive a filtered environment:
recognized credential names, configured provider key variables and MCP header credential
sources are removed. Runtime and build variables remain. Credential-bearing `NIX_CONFIG`
is removed as a whole. Approval does not restore credentials. This reduces ambient secret
inheritance; unknown names, sockets, credential helpers and readable files remain outside
that guarantee.

On top of that barrier sit the static rules (`tools.Gate`), which cover what the barrier
cannot see and do not restate it — a filesystem-write rule would prompt twice for one
decision. They cover network egress, remote execution and side effects (`ssh`,
`git push`, a publish), local destruction the barrier permits (`git reset --hard`), data
leaving the machine, privilege (`shutdown`, `sudo`), fork bombs and secret reveals; a
match was already approved, so it runs unsandboxed without prompting twice. read, write,
edit, search and sessions reads pause before touching a secret path (~/.ssh, ~/.gnupg, ~/.aws,
~/.config/sops, /etc/ssh, /run/agenix, /run/agenix.d, /etc/agenix). Checks compare literal
and resolved requests against literal and resolved secret roots, so relocating a protected
directory through a symlink does not remove its protection. Resolution errors require approval.

Rules are declared in the tool's own file via `Gate`; `yap guard`, the Board and
`tools.Match` → `safety.MatchRules` all read that one registry, walking it in
declaration order and taking the first match as the approval reason.
The optional `guard.network` policy runs after existing rules. It matches configured
ASCII domain suffixes and literal IP CIDRs in Bash command text, Fetch's initial URL
hostname, and decoded MCP argument string values (including nested arrays/objects).
Names normalize case and trailing dots; suffix matches respect label boundaries.
Configuration is validated and installed on each turn; absent/empty policy matches
nothing. The rule appears in `yap guard` and the Board as configuration-dependent.
It performs no DNS lookup, script inspection, runtime monitoring or redirect approval.
Bash/MCP prose mentions can prompt; constructed names and delegated connections can
escape notice. Denial prevents the matched tool call; approval authorizes the whole
call, retains existing approval/sandbox semantics, and never overrides Fetch's SSRF
checks. Existing auto-accept applies. This is a pre-flight reminder, not network
confinement or a destination-scoped capability.
`agent/safety/secrets.go` holds the shared secret-path list; `scrub.go` redacts what
still reaches a result.

Only one Board window is visible across Neovim. `guard()` / `<leader>b` works
from any buffer. If Board is visible in the current tab, the toggle closes it;
if it is in another tab, the toggle moves it here. With no visible Board it opens
below the current editing window or session. With no open sessions it reports
that fact without opening an empty panel. Persistent board buffers retain their
selection, viewport and collapsed branches on reopening. Board is a read-only overview
of all open sessions in this Neovim. Session and subagent rows form an aligned table
without headings, row IDs or blank separators. Unicode `├─`, `└─` and `│` rails
connect child sessions, approvals and history to their owners.
The configured status icon leads root rows; child rows place their icon after
the tree connector, beside the description. There is no repeated state word. The title follows with depth indentation
and no disclosure arrow. Titles use at most 45 display columns and shrink with the
window. Project paths are not displayed. Children use their assigned name instead of a redundant generated
title. Current activity combines the live tool or phase with pending markers;
elapsed time appears only while running. Activity and time columns fit their
content rather than stretching across the window, and empty columns disappear
entirely. Narrow windows prioritize title and state, dropping time first. Board shows no cost or context usage and adds no layout configuration.
Closed settled children sit under a muted “Earlier subagents · N” branch,
collapsed initially. Tab/za toggles ordinary lines, not native folds: no fold
background or italic label. Spawned or loaded children stay in the main tree
across turns and completion, but return to Earlier when closed with `:bd`.
Reopening a child returns it to the main tree. Closing a running child saves
its partial response and reports the stop to its parent before unloading.
Running, failed and approval-blocked children (and their ancestors)
never enter this group. Expansion choices survive refreshes. Earlier subagents
and Recent approvals use plain branch labels without disclosure icons. Recent
approvals starts collapsed and shows its count (`Recent approvals · N`); visible
child rows make expansion apparent. Earlier entries omit individual branch
connectors, retaining the ancestor rail and indentation. Their ancestor rails, icons and titles
use the same non-italic muted history highlight as settled decisions. Earlier
entries show a compact last-activity age using saved updated/created timestamps,
falling back to file mtime. Discovery retains the timestamp; redraws do not read files.

Subagent siblings sort by `created_at` descending, with transcript path as a stable
tie-breaker; missing creation times sort last. Root order remains unchanged.
State and last-activity changes never reorder rows.
Window and buffer lifecycle events coalesce into a next-event-loop refresh and
redraw, after Neovim finishes changing the layout. Buffer deletion must not wait
for a timer or another keypress to update transcript visibility.
Board underlines only the description of each transcript visible in a normal
window in the current tab. Visible subagents have their short names underlined;
bracketed IDs retain their normal styling. Status glyphs always show session state
and are never replaced for visibility.
Root titles follow their status glyph with exactly one space, then a bracketed
short session ID, e.g. `[22-004] Title`, without disclosure padding.
Tree branches start at column zero, with consistent three-column nesting.

Pending approvals occupy the requesting session's activity column: command or
target plus concise reason, replacing redundant approval activity text. Truncation
is marked with an ellipsis. That session row supports approve, deny, raw bash copy,
call inspection and approval navigation. Tab/za reveals the full multiline command
and exact reason; details remain actionable. Settled decisions stay beneath Recent
approvals. Known outside-write-path wording is shortened; unknown wording is retained.
Opening a parent discovers its saved descendants once from project-scoped metadata;
redraws never scan the archive or load child buffers. Saved children remain under
their parent and are replaced without duplication when opened. `<leader>y` remains the
conversation archive picker. A loaded child without an open parent is a root.
Live and finished children remain while their parent is open or the child itself
is loaded.

Session and group rows have no disclosure arrows; their child rows show expansion. `<Tab>` or `za` expands
and collapses them. From inside a group, Tab/za closes the nearest enclosing
group unless the row has its own expandable details; selection returns to its
heading while retaining its screen position where viewport clamping permits. Enter also toggles Earlier and Recent approvals headings;
on session rows it inspects the transcript or pending call. Recent approvals are flat, newest-first lines:
Allowed, Auto-allowed, Denied or Timed out, followed by the tool and target.
The history heading shares the sibling rail with child sessions and Earlier
subagents, with decisions nested beneath it. A dedicated history highlight uses the muted Comment foreground but
explicitly disables italic and bold, including after a colourscheme change.
They have no folds, background, reason or age; inspect opens the full call.
Incoming events never take focus or move the cursor to new work. Refreshes preserve
the selected row and cursor column in each window, including on
blank lines. They preserve the screen position while rows overflow, but clamp the
viewport after shrinkage, collapse, resize or reopening so empty bottom space never
hides available rows above. When all rows fit, the viewport starts at line one.
Hidden selections fall back to their nearest visible ancestor;
otherwise keep the nearest surviving line. Unchanged text is not rewritten.
The toolbar shows the panel title, parked count and auto-accept indicator, not
a repeated history count, session ID or description. History counts live on the group heading.

`r`/`d` answer only the selected approval. `i` replaces Board with the selected
transcript in its current window, revealing the pending or historical call when
applicable. `<CR>` opens the selected session,
activity or tool transcript like quickfix, in the last normal editing window in the
current tab, falling back to a split above Board. Board-local `Ctrl-W v` and
`Ctrl-W s` open the selected transcript or call in a new vertical or horizontal
split of that editing window, never of Board. Focus moves to the new split.
Board stays open. `Y` keeps copying
the selected bash command. `]a`/`[a` navigate all visible approvals and `]r`/`[r`
navigate roots. In transcripts, `]y`/`[y` replace the current window with the next
or previous loaded session in the visible Board order and synchronize its selection,
without focusing another window or expanding groups. Without a visible Board,
they follow the complete open-session tree. From Board, `]y`/`[y` open the next or previous transcript in the last editing
window, keeping Board visible and synchronized. They wrap through visible loaded session and
subagent rows, skipping groups, decisions and unloaded saved children without
expanding collapsed branches. `s` opens scratch and `t` opens
the existing live tail for the selected row's actual session or subagent, not
the drawer's invoking owner or the subagent's parent. Scratch and output share one companion window below Board; switching preserves
both buffers. Closing the companion returns to Board. `s` and `<leader>s` in
Board open scratch for the selected actual session, adopting saved children
without replacing any transcript window. From a transcript, `<leader>s` opens
scratch below that transcript. Invoking scratch from elsewhere focuses an already
visible scratch in this tab; invoking from scratch closes it. Draft cursor and
normal-mode entry are preserved. Other tabs are never selected by these toggles. The contextual `t` hint appears
for loaded sessions, including before output arrives, and never on a parked approval.
`t` on a parked approval explains that the call has not run. An empty tail says
"No tool output yet" in its winbar and follows subsequent output. History
opens the session tail, not output stored for that call. The standalone live
shortcut still opens an empty tail. The contextual footer contains only `r` approve /
`d` deny on approvals, `<CR>` open, `t` output for loaded sessions (never on parked
approvals), and `?` help. `?` opens `:help yap-guard-shortcuts` in a normal help window, leaving Board
open. Help sits at the right of the statusline, or inline in the buffer fallback.
Labels use StatusLine or StatusLineNC, and keys use the same colours with bold.
The buffer fallback uses Normal with bold keys. Theme changes refresh these
styles without replacing explicit user overrides. The shortcut list lives in the
documentation, not a duplicated overlay.
It labels session auto-accept as dangerous. `a` toggles
auto-accept only for the selected row's session owner; a subagent inherits its
parent's owner. Auto-accept includes parked approvals, lasts for the session's
lifetime and inherits to children as before, never to unrelated sessions.
The session winbar keeps its auto-accept shield; a subagent's active winbar also
shows the auto-approval label while its parent's auto-accept is enabled.

bash's rules match the parsed command line (`safety.ParseShell`, on `mvdan.cc/sh/v3`),
so wrappers, quoting, `~`/`$HOME` and `$(…)` nesting need no per-pattern handling. A
computed command name (`eval "$CMD"`, `xargs`) is invisible — flag the *runner* instead
— and a command that does not parse trips no rule, so never write a rule that must fail
closed. Denial, timeout and the absence of a serve process all deny. The list is a
pre-flight tripwire; the sandbox is the hard boundary (write and read, not network or
confidentiality).

#### R-live-output-tail — Live tool output never enters the session buffer

The buffer is the parseable conversation document (R-buffer-only-state); streaming
command output into it forces incremental escaping, dangling-region repair and post-turn
dedup. Instead each session has ONE persistent live tail (`Yap Tail: <session>`): bash
announces its temp log via a `tool_start` frame and streams output as `tool_output`
deltas, the Lua side appends new bytes into the tail (a `$ command` header per call),
and live() opens it. The tail is never replayed from the audit log — the full output
lives in the tool's temp log, and the audit log carries the truncated result.

The session buffer only gets one-shot, append-only writes: the tool header when the call
commits, the result when it finishes. Explicit document operations may rewrite existing
content: `:YapClear` replaces old result bodies with a pointer to the audit log (path
plus the line range holding that call's record), `:YapCompact` can delete superseded
history after confirmation, and the frontmatter changes with the selected model; `usage`
folds into the winbar's in-memory totals. Why: output exists in exactly one place.

#### R-audit-log — The audit log is the durable record of everything the context doesn't carry

`audit.jsonl` sits beside the session markdown (or, for a transcript outside the
sessions root, in the central `data_dir` its frontmatter records) — one session
directory per `<cwd-slug>/<yy-mm>/<dd>-<sequence>/` holding `session.md`; subagents nest
in the parent's `<yy-mm>/`; named forks live at `<cwd-slug>/<name>/`.

It is JSON Lines, append-only, written by the Lua side from event frames: full tool
arguments, full results, `attachment` events for image imports, approval decisions, one
journal line per turn (model, tokens, cost, ms), and one `summary` line per generated
session description (`kind` `user` or `answer` plus the `description`), so the history
of auto-generated titles is durable. Streamed bash output is NOT duplicated here
(R-live-output-tail). The file is the authoritative record and survives restarts; a fork
copies it, and a `:file`/`:saveas` rename keeps it. Tool-call arguments are scrubbed as
decoded JSON, recursively including embedded JSON strings and sensitive fields. Redaction
changes only the audit copy, never the arguments passed to execution.

OpenAI HTTP attempts emit `cache_request`, `cache_response`, and `cache_stream`
records, joined by a process-local `request_seq`. They retain request field/item
SHA-256 fingerprints, cache settings, allowlisted routing/rate-limit headers,
HTTP status and timing, response IDs, and raw token usage. These records never
contain authorization, cookies, prompt text, tool schemas, or output text.
Fingerprints describe the serialized request, not the server's tokenized prefix;
a mismatch locates a change but does not by itself explain a cache miss.

Session *data* directories under the sessions root are mode 0700 (a project directory
holding a portable transcript is only created, never chmodded) and the session markdown,
notes and audit log files mode 0600 — transcripts and tool output routinely contain
secrets, so nothing in the session directory is world-readable.

### Neovim presentation and turn lifecycle

#### R-error-surface — Errors surface three ways

`vim.notify` (transient), winbar error state (persistent until the next accepted send,
restored on reopen when the error marker is the one directly before the trailing
prompt), and a parse-excluded buffer marker after the partial reply (record). The marker
poisons the assistant block it follows, so neither marker nor partial is re-sent on
retry; spawn failures of the binary are reported the same way. Stopping shows an
unwinding icon beside the spinner while the backend finishes the current step; a stop
keeps the partial answer and opens a fresh prompt. Only a second, hard stop within the
first ten seconds of the send removes the partial and restores the sent prompt. Both
keep the stop icon until the next send.

Unexecuted tool calls emitted as plain text, with no native calls in the step, keep
that text but fail the turn with an error marker and a `tool_text_warning` audit
event; they are never parsed into executable calls or retried automatically. Detection
covers flattened `Tool call:` text, named XML invocation/parameter tags and DeepSeek
DSML call containers or named invocations (single- or double-fullwidth-bar delimiters).
Fenced examples and bare mentions of XML/DSML tags do not count as calls.

#### R-health-check — Every silent environment fallback is visible in one place

`:checkhealth harness` reports the environment the plugin runs in: the Neovim version,
the backend binary (and whether `yap tools` answers), the settings file and each
provider's credential, the model group's provider, `rg`, the bash sandbox (installed,
usable, or explicitly UNSANDBOXED), the session data root, the model cache and the
configured MCP servers. Every failing check carries its fix, so a bug report starts from
self-service.

Why: the sandbox falls back to unsandboxed bash with a single warning on the backend's
stderr, invisible from Neovim, and a missing settings file first appeared as a raw wire
error mid-turn. A new silent fallback or first-run failure gets a check here in the same
change.

#### R-presentation-hygiene — Session buffers opt out of redraw-heavy tooling

Session buffers set `b:minidiff_disable = true` so mini.diff does not attach to
transcripts, even though ordinary sessions are listed. An LspAttach guard detaches any
non-yap LSP client buffer-locally, so semantic-token/inlay-hint streams — meaningless on
a transcript — don't pay per-redraw cost, while the `yap lsp` client stays attached
(R-language-intelligence).

They are coloured by Vim's markdown syntax (`syntax/markdown.vim`) instead of the
tree-sitter highlighter, whose per-redraw range is `line('w0')..line('w$')`: with folds
closed that spans thousands of *buffer* rows, so its cost grows with session size and
holding j/k stalls. The syntax engine only evaluates displayed lines and covers inline
emphasis plus embedded fence languages (`g:markdown_fenced_languages`, extended with
Go, JavaScript and Mermaid as well as diff and the other built-in fence syntaxes); only the
highlighter is stopped (`session/highlight.lua`), and each syntax group is merged with
the tree-sitter capture for the same construct (a `hi def link` would be ignored,
because `syntax/markdown.vim` already links most of them).

Session buffers also clear the per-keystroke option hooks a markdown setup installs
(`indentexpr`, `formatexpr`): nvim-treesitter sets `indentexpr` for markdown and Vim
evaluates it on every new line and on `=`, re-parsing over a fold-wide range. A
transcript is not code. The parser and its injections stay intact — decoration renderers
consume the tree, not the highlighter — and the remaining cost is per *open*, not per
scroll.

#### R-folding — Folding is a projection of anchored structural units

Each window owns its view (initially 2) and open/closed choices: view 1 folds system and
assistant messages (including the newest), view 2 folds system and regions, view 3
removes folds. Explicit view keys reset this window only; native commands and Tab share
state. New folds follow defaults, not neighbours; growing folds retain the user's
choice, and a newly split window inherits the last *selected* view, not always 2. A
mouse click on a closed fold opens it (same state as Tab), focuses the clicked split
like a native click, and puts the cursor on the header in column 0. Clicks on open
content stay native. Opening moves the window only when the body does not fit below the
header; then the header goes to the first usable row. Closing puts the cursor on the
header, and the jump keys (`]t`, `]m`, ...) anchor their target at the top the same way.
Placement is one contract (`anchor` in `ui/fold.lua`) shared by click, Tab and the jumps.

Identity survives position changes and undo through extmarks; streaming updates text and
fold ranges synchronously before yielding, buffering incomplete marker prefixes until
classifiable. Hidden sessions are reconciled on window entry, unchanged ranges are not
recreated, and cursor/scroll restoration is distinct from the explicit follow-tail
behavior.

A fold's leading badge lives in the sign column, chosen by precedence: an abnormal
outcome (Error, Timed out, exit code) beats a guard refusal (Denied), which beats a
privileged escalation (Sudo), which beats the muted context badges (Approved,
Auto-approved, Cleared), which beat the informational markers. Auto-approved calls use
the Board's auto-accept shield without a suffix. Search, glob, fetch,
models, and sessions carry tool identity icons. Edit and write keep their diff counts
without identity icons, and reads get an identity icon only for skill files. A
subagent delegation and a bash call's program (a curated allowlist of command
glyphs, else a generic terminal) also have icons. An exit badge's glyph
says what the code means (`1` error, `127` not found, `126` not executable,
`128+`/`-1` killed by signal, alert otherwise) and never shows the number. A badge also
marks a fork fold, a tool's latest guard decision time, a long bash call's duration, and
an edit/write's added/removed counts (+3/-2); it rides the anchor extmark so it shows
open or closed, follows the colorscheme, and `nerd_font = false` swaps the glyphs for
plain Unicode. A settled fold omits its line count; only a block still streaming in
shows one.

Message headings carry no gutter badge: a bare context percentage in two cells
is ambiguous. Each answer's recorded context fill, model and cost remain in its
fold summary; the winbar shows current usage.

#### R-async-stream — Replies stream asynchronously into an editable buffer

gptel-style: prose and sequential tool regions append at the end of the buffer.
Parallel rounds publish every call's complete, non-nested region in model order before
execution. Each region shows queued or running state and receives its result as soon as
that call finishes, independent of earlier calls. Turn-local slot IDs and extmarks route
these insertions; deleting a region prevents a late result from recreating it. A terminal
turn settles unfinished slots and removes their loading state. Native model results and
the replay cache still follow model order. Live slot state is transient, never a second
conversation store.

The buffer stays editable while a reply streams in. Editing above the
streaming reply is safe; typing inside/below it interleaves with the stream. Accepted
trade-off; the fix (extmark insertion point) is not done.

A window whose cursor sits on the last line FOLLOWS the stream (the Lua side re-pins the
cursor after every append, because Neovim never scrolls a window for an API edit). A
window scrolled away is NEVER dragged during the stream, and nothing moves from a
non-normal mode. (The one exception: a completed turn puts the cursor on the empty prompt
line after the new `# @user` heading, for a window that was following.)

A session's `serve` process decodes frames across turns. Each send creates a fresh
active turn owning its reply anchor, pending text and flush timer, follower state, and
stop and close requests. Its elapsed clock starts at dispatch, including for a hidden
subagent; opening or hiding its buffer must not start or reset that clock. The session
picker reads elapsed time from that running turn, never from window state. Terminal
frames, process exit and pipe failures finalize it through the same path. Wiping the
buffer detaches the turn and cancels its timer before stopping the process.
A send reserves per-buffer preflight ownership before yielding to a document query or
UI callback. Stop and teardown invalidate that reservation; resumed work must still own
it before changing the transcript or dispatching a request.

#### R-turn-complete-event — Turn completion is a first-class event

After a successful terminal frame, the Lua side emits `User YapTurnDone` with
`data = { buf, turn, close_requested }`. `turn` is the binary's `turn_end` payload —
model, prompt, completion, cost, ms (plus `cache_read`/`cache_write` when observed) —
present whenever the turn reached the recorder. `close_requested` is true when the
buffer will be wiped after the event. Spawn errors, backend exits before completion, and
replies with an agent error marker (an empty completion, the tool-iteration bound) do
not emit the event.

The default handler (installed by setup(), disabled with `notify_done = false`) calls
vim.notify — only for a buffer not visible in any window, never on the error path (which
already notifies, R-error-surface), and suppressed when `close_requested` is set.
Delegated child results and failures are reported to the running parent, not toasted
separately.

The icon-only winbar rollup counts open sessions by state, including the one in
view, so switching buffers does not change its totals. When Board is visible in
the same tab, the aggregate winbar rollup and reusable overview segment are hidden;
the current session's own status and details remain. Closing Board restores them. A completed turn updates
the waiting count: an imperative UI hint like `errors`/`yap_usage`, not conversation state
(R-buffer-only-state), and reopened sessions seed it from their content. Why: a "working
→ blocked → idle" notification is a completion *event*, so an autocmd is the
Neovim-native hook (noice/nf-notify, chaining a next send).
