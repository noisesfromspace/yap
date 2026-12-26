package turn

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"regexp"
	"strings"
	"time"

	"boers.email/yap/agent/config"
	"boers.email/yap/agent/document"
	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/llm/goai"
	"boers.email/yap/agent/price"
	"boers.email/yap/agent/render"
	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

// ─── Wire types (stdin) ────────────────────────────────────────────────────

type Message struct {
	Role       string          `json:"role"`
	Content    string          `json:"content"`
	ToolCalls  json.RawMessage `json:"tool_calls,omitempty"`
	ToolCallID string          `json:"tool_call_id,omitempty"`
}

type Request struct {
	// Messages is the one-shot `yap send` shape: already-flattened messages.
	// A serve turn instead sends Transcript and lets the backend flatten it.
	Messages []Message `json:"messages"`
	// Transcript is the raw session markdown for a serve turn. When set,
	// System (the About Yap boilerplate) is prepended and Context (the
	// plugin-provided context tail) is appended to the trailing user message.
	Transcript string    `json:"transcript,omitempty"`
	System     string    `json:"system,omitempty"`
	Context    string    `json:"context,omitempty"`
	Tools      *[]string `json:"tools,omitempty"` // nil: all tools; child agent: allowlist
	// Cwd is the frontend's working directory at send time. Request-only,
	// like the context tail: the serve process's own cwd is fixed when the
	// buffer spawns it, so without this a `:cd` in Neovim would leave the
	// documented "default: the Neovim cwd" of bash (and the project
	// root in the outside-root write note) pointing at the directory the
	// session was started in. Empty for a one-shot `yap send`.
	Cwd string `json:"cwd,omitempty"`
	// AssetsDir is the per-session folder for durable session files (image
	// attachments, scratch files). Set by the frontend from the session
	// folder so those files live with the session instead of the system temp
	// dir. Empty for a one-shot `yap send`.
	AssetsDir string `json:"assets_dir,omitempty"`
	// CacheDir is the session's regenerable scratch folder (build caches,
	// fetched downloads, quick-inspection clones) — the non-synced counterpart
	// to AssetsDir. Set by the frontend from the session folder so big or
	// re-derivable files land outside the synced sessions tree. Empty for a
	// one-shot `yap send`.
	CacheDir string `json:"cache_dir,omitempty"`
	// SessionsDir is the frontend's session-data root (its configured
	// sessions_dir), for the `sessions` tool to list/search/read other saved
	// sessions. Set by the frontend from the live config; empty for a
	// one-shot `yap send`.
	SessionsDir string `json:"sessions_dir,omitempty"`
}

// providerToolDefs converts registered tools (compiled-in plus MCP) to adapter Tool definitions.
func providerToolDefs(allowed *[]string) []llm.Tool {
	permitted := map[string]bool{}
	if allowed != nil {
		for _, name := range *allowed {
			permitted[name] = true
		}
	}
	all := tools.All()
	if len(all) == 0 {
		return nil
	}
	defs := make([]llm.Tool, 0, len(all))
	for _, t := range all {
		if allowed != nil && !permitted[t.Name] {
			continue
		}
		defs = append(defs, llm.Tool{
			Name:        t.Name,
			Description: t.Description,
			InputSchema: json.RawMessage(t.Schema),
		})
	}
	return defs
}

// buildLLMMessages converts flattened transcript messages (role + text) into
// the adapter message list: image references in user content become parts,
// and any unsupported role is rejected.
func buildLLMMessages(msgs []document.Message) ([]llm.Message, error) {
	out := make([]llm.Message, 0, len(msgs))
	for _, m := range msgs {
		var role llm.Role
		switch m.Role {
		case "system":
			role = llm.RoleSystem
		case "user":
			role = llm.RoleUser
		case "assistant":
			role = llm.RoleAssistant
		default:
			return nil, wire.CodedError{Code: wire.CodeInvalidParam, Err: fmt.Errorf("unsupported message role %q", m.Role)}
		}
		var content []llm.Part
		if m.Content != "" {
			if role == llm.RoleUser {
				c, err := userParts(m.Content)
				if err != nil {
					return nil, err
				}
				content = c
			} else {
				content = append(content, llm.Part{Type: llm.PartText, Text: m.Content})
			}
		}
		out = append(out, llm.Message{Role: role, Content: content})
	}
	return out, nil
}

// appendContextTail appends an optional plugin-provided per-send context to the
// trailing user message, or adds a trailing user message when there is none
// (R-request-context-tail).
func appendContextTail(msgs []document.Message, tail string) []document.Message {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			msgs[i].Content += "\n\n" + tail
			return msgs
		}
	}
	return append(msgs, document.Message{Role: "user", Content: tail})
}

// normalizeMessages drops reasoning parts and per-provider metadata so a
// native history can cross a provider boundary. Reasoning blobs are opaque to
// other providers (DeepSeek hard-fails on foreign reasoning_content); the next
// model re-reasons from the surviving text, tool calls and results.
func normalizeMessages(msgs []llm.Message) []llm.Message {
	out := make([]llm.Message, 0, len(msgs))
	for _, m := range msgs {
		content := make([]llm.Part, 0, len(m.Content))
		for _, p := range m.Content {
			if p.Type == llm.PartReasoning {
				continue
			}
			p.ProviderOptions = nil
			p.CacheControl = ""
			content = append(content, p)
		}
		if len(content) == 0 {
			continue // a reasoning-only message has no visible content to carry over
		}
		out = append(out, llm.Message{Role: m.Role, Content: content})
	}
	return out
}

// ─── Agent loop ──────────────────────────────────────────────────────────────

type step struct {
	text               string
	calls              []llm.ToolCall
	finishReason       string
	prompt, completion int
	reasoning          int
	cacheRead          int
	cacheWrite         int
	// Buffer-write state at return, for block spacing in the agent loop.
	outWrote bool // anything was written (false: cursor still on the empty line)
	outTrail int  // trailing newlines of everything written
	// The exact assistant message(s) GoAI produced for this step (ordered
	// parts + provider metadata); appended verbatim to history.
	responseMessages []llm.Message
}

// boundary is a pending mid-turn injection from the frontend, delivered at
// the next model boundary (before the next generation step). A non-empty
// steer is a user message to inject; provider/model (non-empty together)
// switch the generation model for the remainder of the turn.
type Boundary struct {
	Steer    string
	Provider string
	Model    string
}

// streamStep runs one generation step via the adapter. It writes thinking
// markers and streams assistant prose live. Prose from a tool-bearing round
// stays where it streamed (before the tool regions), matching the model's
// part order: preamble text precedes the calls it introduces.
func streamStep(ctx context.Context, model llm.LanguageModel, messages []llm.Message, out *bufio.Writer, wrote bool, allowed *[]string, cacheKey string) (*step, error) {
	stream, err := model.DoStream(ctx, llm.Params{Messages: messages, Tools: providerToolDefs(allowed), PromptCacheKey: cacheKey})
	if err != nil {
		return nil, err
	}

	t := &step{}
	inThinking := false
	sawThinking := false
	esc := render.NewCommentEscaper(out)
	prose := render.NewProseEscaper(out)
	firstWrite := func() {
		if !wrote {
			out.WriteString("\n")
			wrote = true
		}
	}
	// closeThinking ends the open thinking comment with `-->` on its own
	// line. The escaper flushes streamed text without a trailing newline,
	// so the closer must add one — unless the final reasoning chunk already
	// ended with one, in which case an extra blank line would leak into the
	// comment.
	closeThinking := func() {
		esc.Flush()
		if !esc.LastNL() {
			out.WriteString("\n")
		}
		out.WriteString("-->\n\n")
		inThinking = false
	}

	for ev := range stream.Events {
		switch ev.Type {
		case llm.EventReasoning:
			if !inThinking {
				firstWrite()
				out.WriteString("<!-- yap:thinking\n")
				inThinking = true
				sawThinking = true
				t.outWrote = true
			}
			esc.WriteString(ev.Text)
		case llm.EventText:
			if inThinking {
				closeThinking()
				ev.Text = strings.TrimLeft(ev.Text, "\n")
			}
			if ev.Text == "" {
				break
			}
			firstWrite()
			prose.WriteString(ev.Text)
			t.text += ev.Text
			t.outWrote = true
		}
	}

	prose.Flush()

	if inThinking {
		closeThinking()
		// Thinking-only round still wrote a region that self-terminates
		// with a blank line; report spacing to the caller.
		t.outWrote = true
		t.outTrail = 2
	} else if sawThinking && t.text == "" {
		// We opened and closed thinking earlier (before any assistant text),
		// ensure spacing is reported.
		t.outWrote = true
		t.outTrail = 2
	}

	res := stream.Result()
	// A user cancel mid-stream may surface as a provider stream error, or —
	// because the SDK closes the response body on cancellation — as a clean
	// EOF with no error at all. Check the turn context first so a cancel
	// always looks like cancellation, never a successful (truncated) answer.
	if ctx.Err() != nil {
		return t, ctx.Err()
	}
	if res.Err != nil {
		// Report what was already emitted (if anything) so the caller can
		// decide whether a retry is safe: a mid-stream error after text has
		// streamed cannot be retried without corrupting the document.
		return t, res.Err
	}

	if len(res.ToolCalls) > 0 && len(res.ResponseMessages) == 0 {
		return nil, errors.New("provider returned tool calls without a replayable assistant message")
	}
	t.finishReason = res.FinishReason
	t.calls = res.ToolCalls
	t.prompt = res.Usage.PromptTokens
	t.completion = res.Usage.CompletionTokens
	t.reasoning = res.Usage.ReasoningTokens
	t.cacheRead = res.Usage.CacheReadTokens
	t.cacheWrite = res.Usage.CacheWriteTokens
	t.responseMessages = res.ResponseMessages

	if t.text != "" {
		t.outTrail = trailingNL(t.text)
	}
	return t, nil
}

// A model occasionally writes a tool call as ordinary prose instead of a
// native tool call. Common shapes are the flattened transcript form
// (`Tool call: <name>` / `Arguments: …`), the Anthropic-style
// `<invoke>`/`<parameter>` XML convention, and DeepSeek DSML.
// Nothing in the harness emits these as live output, so a match means an
// intended call never ran. Detection is advisory: a false positive only
// surfaces a warning — it never blocks or rewrites the answer.
//
// A call that is merely *described* (documentation, examples, code blocks)
// must not match: only text outside fenced code blocks is inspected, and an
// XML match needs structural evidence of a real invocation — a tag carrying
// a tool or parameter name — not a bare mention of `<invoke>`/`<parameter>`.
var (
	flattenedToolCallRe = regexp.MustCompile(`(?m)^Tool call:\s*(\S+)\s*$`)
	xmlToolCallRe       = regexp.MustCompile(`(?i)<\s*(?:antml:)?(?:invoke|parameter)\b[^>]*\bname\s*=`)
	dsmlToolCallRe      = regexp.MustCompile(`(?i)<｜{1,2}DSML｜{1,2}\s*(?:(?:function_calls|calls)\s*>|invoke\b[^>]*\bname\s*=)`)
)

// stripFences removes fenced code blocks (``` and ~~~) so a quoted example
// of the tool-call syntax is not mistaken for a live call. A model that
// really wants to run a tool emits the XML bare, never fenced. Fence tracking
// follows render.FenceLine (the shared CommonMark grammar), not the old
// exactly-three-char heuristic.
func stripFences(text string) string {
	var out []byte
	var fence render.FenceTracker
	for len(text) > 0 {
		i := strings.IndexByte(text, '\n')
		var line, rest string
		if i < 0 {
			line, rest = text, ""
		} else {
			line, rest = text[:i], text[i+1:]
		}
		if !fence.Step(line) {
			out = append(out, line...)
			out = append(out, '\n')
		}
		text = rest
	}
	return string(out)
}

// detectTextToolCall reports whether the assistant text looks like an
// unexecuted tool call and, when it does, a short label for the message.
// The flattened tool name is sanitized so it cannot close the error marker
// comment early.
func detectTextToolCall(text string) (string, bool) {
	body := stripFences(text)
	if m := flattenedToolCallRe.FindStringSubmatch(body); m != nil {
		return "text tool call (" + strings.ReplaceAll(m[1], "-->", "-- >") + ")", true
	}
	if dsmlToolCallRe.MatchString(body) {
		return "DeepSeek DSML tool call", true
	}
	if xmlToolCallRe.MatchString(body) {
		return "XML <invoke> tool call", true
	}
	return "", false
}

// maxToolIterations bounds the agent loop: one generation step per
// iteration, capped so a model stuck emitting tool calls cannot loop
// forever.
const maxToolIterations = 300

// toolDurationThreshold is the wall-clock time a bash call must exceed before
// its transcript records the duration (shown on the closed tool fold). A var
// so tests can lower it without sleeping ten seconds.
var toolDurationThreshold = 10 * time.Second

// bashPrograms returns the distinct command names a bash call will run —
// wrappers stripped by safety.ParseShell, so `sudo -n git` arrives as "git" —
// plus whether any command is reached through sudo/doas. Empty when the
// command does not parse; capped so a pathological one-liner cannot bloat the
// event.
func bashPrograms(command string) (progs []string, priv bool) {
	cmds, ok := safety.ParseShell(command)
	if !ok {
		return nil, false
	}
	seen := make(map[string]bool, len(cmds))
	for _, c := range cmds {
		if c.Priv {
			priv = true
		}
		if c.Name != "" && !seen[c.Name] {
			seen[c.Name] = true
			progs = append(progs, c.Name)
		}
	}
	if len(progs) > 8 {
		progs = progs[:8]
	}
	return progs, priv
}

func trailingNL(s string) int {
	n := 0
	for n < len(s) && s[len(s)-1-n] == '\n' {
		n++
	}
	return n
}

// providerFactory builds a Yap provider for the given configured provider.
var providerFactory = func(name string, prov config.Provider) (llm.Provider, error) {
	return goai.NewProvider(llm.ProviderConfig{
		Name:        name,
		BaseURL:     prov.BaseURL,
		APIKey:      os.Getenv(prov.APIKeyEnv),
		Token:       config.AuthToken(prov),
		AuthOptions: config.AuthOptions(prov),
		Options:     prov.Options,
	})
}

// Send runs one turn from a JSON request on in, writing the streamed reply
// to outw. It is the one-shot "yap send" path (no mid-turn steering).
func Send(providerName, model string, in io.Reader, outw io.Writer) error {
	var req Request
	if err := json.NewDecoder(in).Decode(&req); err != nil {
		return fmt.Errorf("read request from stdin: %w", err)
	}
	return Run(context.Background(), providerName, model, req, outw, func() Boundary { return Boundary{} }, nil)
}

// Run runs one agent loop with no cross-turn native history: every turn is
// built from the flattened transcript alone.
func Run(ctx context.Context, providerName, model string, req Request, outw io.Writer, poll func() Boundary, shouldStop func() bool) error {
	return RunCached(ctx, providerName, model, req, outw, poll, shouldStop, nil)
}

// RunCached runs one agent loop. poll is consulted before each generation
// step after the first: it returns a pending steering message and/or a
// provider/model switch (zero values when none). A steer is written into
// the buffer as a `# @user` block and appended to the native message
// history; a model switch rebuilds the provider/model and continues the
// same turn. Both land at the next tool boundary, so native tool results
// stay native — unlike a stop-and-resend, which flattens them to
// transcript text. shouldStop requests a graceful stop at the next model
// boundary without cancelling the running response or tool calls.
//
// hist, when set, is the session's native history: a turn proven to continue
// the previous one replays its native items (R-prompt-cache) instead of
// re-flattening them, and every completed turn stores its own array for the
// next.
func RunCached(ctx context.Context, providerName, model string, req Request, outw io.Writer, poll func() Boundary, shouldStop func() bool, hist *NativeHistory) (retErr error) {
	start := time.Now()
	if hist != nil && req.Context != "" {
		*hist = NativeHistory{}
		hist = nil
	}
	defer func() {
		if hist != nil && retErr != nil {
			*hist = NativeHistory{} // failed sends cannot extend the last good native prefix
		}
	}()
	// Install the turn's context so foreground tools can abort on cancellation.
	wire.SetTurnContext(ctx)
	defer wire.SetTurnContext(context.Background())
	cfg, err := config.LoadConfig()
	if err != nil {
		return err
	}
	tools.SetNetworkGuard(cfg.NetworkGuard)
	utils.SetFrontendCwd(req.Cwd)
	utils.SetAssetsBase(req.AssetsDir)
	utils.SetCacheBase(req.CacheDir)
	utils.SetSessionsRoot(req.SessionsDir)
	syncMCPTools(ctx, cfg.MCP)
	// Use an opaque session identifier; one-shot sends omit it.
	var promptCacheKey string
	if req.AssetsDir != "" || req.CacheDir != "" {
		base := req.AssetsDir
		if base == "" {
			base = req.CacheDir
		}
		h := fnv.New64a()
		_, _ = h.Write([]byte(base))
		promptCacheKey = fmt.Sprintf("yap:%x", h.Sum64())
	}
	enabled := cfg.Sandbox.Enabled == nil || *cfg.Sandbox.Enabled
	safety.SetSandboxConfig(safety.SandboxConfig{
		Enabled:    enabled,
		AllowWrite: cfg.Sandbox.AllowWrite,
		DenyRead:   cfg.Sandbox.DenyRead,
	})
	tools.SetModelLister(config.ListCombos)
	// totCost accumulates the model-step cost for the turn, so one number
	// lands in the usage event and the audit log.
	var totCost float64
	// resolveModel builds the provider + model for a combo. It is re-run on
	// every mid-turn switch so a stale or bad combo fails loudly instead of
	// silently continuing on the previous model.
	resolveModel := func(provName, mdl string) (llm.LanguageModel, error) {
		prov, ok := cfg.Providers[provName]
		if !ok {
			names := make([]string, 0, len(cfg.Providers))
			for n := range cfg.Providers {
				names = append(names, n)
			}
			return nil, wire.CodedError{Code: wire.CodeInvalidParam, Err: fmt.Errorf("unknown provider %q (configured: %s)", provName, strings.Join(names, ", "))}
		}
		// Login-backed providers and keyless local endpoints need no env-var key.
		if prov.Auth == "" && prov.APIKeyEnv != "" && os.Getenv(prov.APIKeyEnv) == "" {
			return nil, wire.CodedError{Code: wire.CodeInvalidParam, Err: fmt.Errorf("provider %q: env var %s is not set", provName, prov.APIKeyEnv)}
		}
		p, err := providerFactory(provName, prov)
		if err != nil {
			return nil, err
		}
		return p.Model(mdl), nil
	}

	modelImpl, err := resolveModel(providerName, model)
	if err != nil {
		return err
	}

	// Build the flattened request messages. A serve turn carries the raw
	// transcript and the backend flattens it (R-single-reader); the one-shot
	// `yap send` path carries already-flattened messages.
	// base is the flattened input before the request-only tail: that is what
	// the native-history cache compares.
	var base []document.Message
	if req.Transcript != "" {
		base = document.Messages(req.Transcript)
		if req.System != "" {
			base = append([]document.Message{{Role: "system", Content: req.System}}, base...)
		}
	} else {
		base = make([]document.Message, 0, len(req.Messages))
		for _, m := range req.Messages {
			if len(m.ToolCalls) > 0 || m.ToolCallID != "" || m.Role == "tool" {
				return wire.CodedError{Code: wire.CodeInvalidParam, Err: errors.New("persisted native tool messages are unsupported; flatten tool history into transcript text")}
			}
			base = append(base, document.Message{Role: m.Role, Content: m.Content})
		}
	}
	if len(base) == 0 {
		return wire.CodedError{Code: wire.CodeInvalidParam, Err: errors.New("request contains no messages")}
	}
	src := append([]document.Message(nil), base...)
	if req.Context != "" {
		src = appendContextTail(src, req.Context)
	}

	// Tee the turn's own output: the cache uses it next time to prove the
	// transcript still shows exactly what this turn wrote.
	var written strings.Builder
	out := bufio.NewWriter(io.MultiWriter(outw, &written))
	key := cacheKey(providerName, model)
	messages, err := buildLLMMessages(src)
	if err != nil {
		return err
	}
	if native, covered := hist.replay(key, base, document.VisibleLines(req.Transcript)); native != nil {
		// Replay the cached prefix and convert only the new tail.
		tail := append([]document.Message(nil), base[covered:]...)
		if req.Context != "" {
			tail = appendContextTail(tail, req.Context)
		}
		tailMsgs, tailErr := buildLLMMessages(tail)
		if tailErr != nil {
			return tailErr
		}
		messages = append(append(make([]llm.Message, 0, len(native)+len(tailMsgs)), native...), tailMsgs...)
	}
	var totPrompt, totCompletion int
	var totReasoning int
	var totCacheRead, totCacheWrite int
	lastPrompt := 0
	cacheObserved := false
	// contextPromptTokens is the full size of the prompt the model saw on a
	// step, including cached input. The SDK reports uncached input in
	// PromptTokens and the cached portions separately, so the full window
	// occupancy is their sum for every provider.
	contextPromptTokens := func(t *step) int {
		return t.prompt + t.cacheRead + t.cacheWrite
	}
	// stepCost prices one step at the model that produced it; the running
	// total keeps a mid-turn switch honest (each segment billed at its own
	// provider/model rate). Prices come from the committed catalog only.
	stepCost := func(t *step) float64 {
		info, ok := price.Lookup(providerName, model)
		if !ok {
			return 0
		}
		return price.Cost(info, t.prompt, t.cacheRead, t.cacheWrite, t.completion)
	}
	usagePayload := func(prompt, completion, contextPrompt, cacheRead, cacheWrite, reasoning int, includeCache bool) map[string]any {
		m := map[string]any{"prompt": prompt, "completion": completion, "context_prompt": contextPrompt, "reasoning": reasoning}
		if includeCache {
			m["cache_read"] = cacheRead
			m["cache_write"] = cacheWrite
		}
		if info, ok := price.Lookup(providerName, model); ok && info.ContextWindow > 0 {
			m["context_window"] = info.ContextWindow
		}
		if totCost > 0 {
			m["cost"] = totCost
		}
		return m
	}

	// pad() bridges block transitions: one newline after the heading, then
	// exactly one blank line between blocks (R-blank-lines).
	wrote, trail := false, 0
	pad := func() {
		if !wrote {
			out.WriteString("\n") // cursor sits on the empty line after the heading
			wrote, trail = true, 1
			return
		}
		for ; trail < 2; trail++ {
			out.WriteString("\n")
		}
	}

	// A terminal anomaly that does not abort the loop (empty completion, tool
	// iteration cap) is recorded here so the deferred recorder below marks the
	// turn "error" rather than "ok". The serve loop still sees a successful
	// turn (the model is shown the error marker), but the audit log must not
	// call a no-answer turn a success.
	var turnError error
	// A mid-turn model switch leaves the array straddling two models, so such a
	// turn stores nothing for the next one.
	switched := false
	// A terminal audit record is written for every turn.
	defer func() {
		if hist != nil && turnError != nil {
			*hist = NativeHistory{}
		}
		status := "ok"
		var msg string
		switch {
		case errors.Is(retErr, context.Canceled):
			status = "cancelled"
		case retErr != nil:
			status, msg = "error", retErr.Error()
		case turnError != nil:
			status, msg = "error", turnError.Error()
		}
		m := usagePayload(totPrompt, totCompletion, lastPrompt, totCacheRead, totCacheWrite, totReasoning, cacheObserved)
		m["type"] = "turn_end"
		m["status"] = status
		m["model"] = model
		m["ms"] = time.Since(start).Milliseconds()
		if msg != "" {
			m["error"] = msg
		}
		wire.EmitEvent(m)
	}()
	for iter := 0; ; iter++ {
		// Hard cancellation (backend shutdown) stops here before consuming
		// queued steering or model changes. A soft stop is checked after the
		// current model response and tool batch instead.
		if err := ctx.Err(); err != nil {
			return err
		}
		// A graceful stop is checked only between complete model steps, after
		// any tool batch has finished and before queued steering is consumed.
		if iter > 0 && shouldStop != nil && shouldStop() {
			return context.Canceled
		}
		// Mid-turn injections land at the next model boundary — after the
		// previous round's tool batch, before the next generation. Steering
		// appends a native user message; a model switch rebuilds the
		// provider/model for the remainder of the turn. Text and tool history
		// stay native (unlike a stop-and-resend), but a provider switch first
		// normalizes the array: opaque reasoning and provider metadata cannot
		// cross the boundary.
		if iter > 0 {
			b := poll()
			if b.Provider != "" && (b.Provider != providerName || b.Model != model) {
				newImpl, serr := resolveModel(b.Provider, b.Model)
				if serr != nil {
					// A bad combo must not corrupt the turn: keep the current
					// model and surface the failure as an error marker.
					fmt.Fprintf(out, "<!-- yap:error\nmodel switch to %s/%s failed: %s\n-->\n\n", b.Provider, b.Model, serr)
					out.Flush()
					wrote, trail = true, 2
					wire.EmitEvent(map[string]any{
						"type":  "model_change",
						"from":  providerName + "/" + model,
						"to":    b.Provider + "/" + b.Model,
						"error": serr.Error(),
					})
				} else {
					from := providerName + "/" + model
					// A provider boundary cannot carry the old provider's opaque
					// reasoning/metadata forward (see normalizeMessages); rebuild
					// the array provider-neutrally so the next model re-reasons
					// from the visible content instead of choking on foreign
					// reasoning items.
					if b.Provider != providerName {
						messages = normalizeMessages(messages)
					}
					providerName, model = b.Provider, b.Model
					modelImpl = newImpl
					switched = true
					payload := render.MarshalCommentJSON(map[string]any{
						"from": from,
						"to":   providerName + "/" + model,
					}, "")
					fmt.Fprintf(out, "<!-- yap:model %s -->\n\n", payload)
					out.Flush()
					wrote, trail = true, 2
					wire.EmitEvent(map[string]any{
						"type":     "model_change",
						"from":     from,
						"to":       providerName + "/" + model,
						"provider": providerName,
						"model":    model,
					})
				}
			}
			if b.Steer != "" {
				fmt.Fprintf(out, "# @user\n%s\n\n# @assistant\n\n", render.EscapeProseText(b.Steer))
				out.Flush()
				wrote, trail = true, 2
				wire.EmitEvent(map[string]any{"type": "steer", "text": b.Steer})
				messages = append(messages, llm.Message{
					Role:    llm.RoleUser,
					Content: []llm.Part{{Type: llm.PartText, Text: b.Steer}},
				})
			}
		}
		// Prompt-cache breakpoint at the end of stable history (the last
		// assistant message): the trailing user message is excluded because it
		// carries the transient plugin context tail (R-request-context-tail).
		// Anthropic maps CacheControl to cache_control; OpenAI/Gemini/DeepSeek/...
		// ignore it.
		if iter == 0 {
			for i := len(messages) - 1; i >= 0; i-- {
				if messages[i].Role == llm.RoleAssistant {
					if c := messages[i].Content; len(c) > 0 {
						c[len(c)-1].CacheControl = "ephemeral"
					}
					break
				}
			}
		}
		t, err := streamStep(ctx, modelImpl, messages, out, wrote, req.Tools, promptCacheKey)
		if err != nil {
			// No retry past the first chunk (R-retry-one-layer).
			return err
		}
		totPrompt += t.prompt
		totCompletion += t.completion
		totReasoning += t.reasoning
		totCacheRead += t.cacheRead
		totCacheWrite += t.cacheWrite
		if t.cacheRead > 0 || t.cacheWrite > 0 {
			cacheObserved = true
		}
		totCost += stepCost(t)
		lastPrompt = contextPromptTokens(t)
		if t.prompt+t.completion+t.cacheRead+t.cacheWrite > 0 {
			m := usagePayload(totPrompt, totCompletion, lastPrompt, totCacheRead, totCacheWrite, totReasoning, cacheObserved)
			m["type"] = "usage"
			// Cumulative fields above drive the winbar totals; the step_*
			// fields are this step alone, which is what tells reuse apart
			// from re-billing. The first step of a turn can only reuse the
			// previous turn's history; later steps of the same turn reuse
			// everything the turn already sent.
			m["step"] = iter + 1
			m["step_prompt"] = t.prompt
			m["step_completion"] = t.completion
			m["step_reasoning"] = t.reasoning
			m["step_cache_read"] = t.cacheRead
			m["step_cache_write"] = t.cacheWrite
			wire.EmitEvent(m)
		}
		if t.outWrote {
			wrote, trail = true, t.outTrail
		}

		if len(t.calls) == 0 {
			if label, ok := detectTextToolCall(t.text); ok {
				// The model wrote a tool call as prose (flattened transcript
				// form, <invoke> XML, or DSML) instead of a native tool call, so
				// nothing ran. Surface it and stop — the intended call must
				// not be silently dropped from the transcript.
				pad()
				fmt.Fprintf(out, "<!-- yap:error\nmodel emitted a %s as plain text; the tool was not executed\n-->\n\n", label)
				wire.EmitEvent(map[string]any{"type": "tool_text_warning", "detail": label})
				turnError = fmt.Errorf("model emitted a %s as plain text", label)
			} else if strings.TrimSpace(t.text) == "" {
				// An empty completion is always an anomaly (provider hiccup,
				// token budget eaten by reasoning, model expected tools that
				// are not compiled in). Never fail silently.
				reason := t.finishReason
				if reason == "" {
					reason = "unknown"
				}
				pad()
				fmt.Fprintf(out, "<!-- yap:error\nmodel returned an empty completion (finish_reason: %s)\n-->\n\n", reason)
				turnError = fmt.Errorf("model returned an empty completion (finish_reason: %s)", reason)
			}
			// The final answer was streamed as prose and is not yet part of
			// messages; append it so the native array the next turn replays
			// covers the whole assistant block (R-prompt-cache). Prefer the
			// provider's verbatim message (reasoning and metadata intact);
			// fall back to the streamed text when the adapter reports no
			// replayable message.
			if len(t.responseMessages) > 0 {
				messages = append(messages, t.responseMessages...)
			} else if strings.TrimSpace(t.text) != "" {
				messages = append(messages, llm.Message{
					Role:    llm.RoleAssistant,
					Content: []llm.Part{{Type: llm.PartText, Text: t.text}},
				})
			}
			if shouldStop != nil && shouldStop() {
				return context.Canceled
			}
			break // final answer streamed; turn complete
		}

		if iter >= maxToolIterations {
			pad()
			fmt.Fprintf(out, "<!-- yap:error\nreached %d tool iterations without a final answer\n-->\n\n", maxToolIterations)
			turnError = fmt.Errorf("reached %d tool iterations without a final answer", maxToolIterations)
			break
		}

		// Append the exact assistant message(s) GoAI produced — ordered
		// parts and provider metadata (reasoning items/encrypted content,
		// signatures, thought signatures, reasoning_content) intact — then
		// execute each call and append native tool-result messages.
		messages = append(messages, t.responseMessages...)
		// Parallel slots stream independently; canonical regions and native
		// results still follow model order. Only TextWriter supports slots.
		if isParallelRound(t.calls, req.Tools) {
			pad()
			out.Flush()
			var canonical io.Writer = out
			framed := wire.UsesToolSlots(outw)
			if framed {
				// Do not also send these regions as text frames. The cache
				// nevertheless needs the same complete transcript as plain send.
				canonical = &written
			}
			results := runParallelRound(t.calls, iter, framed, canonical)
			for i, call := range t.calls {
				messages = append(messages, llm.Message{
					Role: llm.RoleTool,
					Content: []llm.Part{{
						Type: llm.PartToolResult, ToolCallID: call.ID,
						ToolName: call.Name, ToolOutput: results[i].result,
					}},
				})
			}
			wrote, trail = true, 2
			out.Flush()
			continue
		}
		for _, call := range t.calls {
			// Flush the session-visible call before publishing its audit event.
			// Both are frames on one channel, so the header is on the wire
			// before the tool_call event (and any tool_output that follows).
			pad()
			render.EmitToolHeader(out, call)
			// Full call and result are recorded in the audit log (R-audit-log).
			wire.EmitEvent(map[string]any{"type": "tool_call", "id": call.ID, "name": call.Name, "args": safety.ScrubToolArgs(string(call.Input))})
			start := time.Now()
			finish := wire.CaptureApprovalDecisions()
			value := callTool(call, req.Tools)
			decisions := finish()
			duration := time.Since(start)
			result, ui := value.result, value.ui
			render.EmitToolResult(out, result, ui)
			var events []any
			for _, decision := range decisions {
				events = append(events, decision)
			}
			// A long bash call records its duration in the transcript so the
			// closed tool fold can show it.
			if call.Name == "bash" && duration >= toolDurationThreshold {
				events = append(events, map[string]any{
					"type": "tool_duration",
					"name": "bash",
					"ms":   duration.Milliseconds(),
				})
			}
			if value.outcome != nil {
				// Denials/timeouts are already represented by guard decisions.
				guarded := false
				for _, decision := range decisions {
					if decision.Outcome == "denied" || decision.Outcome == "timeout" {
						guarded = true
					}
				}
				if !guarded {
					events = append(events, value.outcome)
				}
			}
			// A bash call's program trail badges the tool fold's sign column
			// once the tool has finished.
			if call.Name == "bash" {
				var a struct {
					Command string `json:"command"`
				}
				if json.Unmarshal(call.Input, &a) == nil && strings.TrimSpace(a.Command) != "" {
					if progs, priv := bashPrograms(a.Command); len(progs) > 0 || priv {
						events = append(events, map[string]any{
							"type":  "tool_program",
							"name":  "bash",
							"progs": progs,
							"priv":  priv,
						})
					}
				}
			}
			render.EmitToolEvents(out, events...)
			render.EmitToolCloser(out)
			wire.EmitEvent(map[string]any{"type": "tool_result", "id": call.ID, "name": call.Name, "bytes": len(result), "result": result})
			wrote, trail = true, 2 // regions self-terminate with a blank line
			messages = append(messages, llm.Message{
				Role: llm.RoleTool,
				Content: []llm.Part{{
					Type:       llm.PartToolResult,
					ToolCallID: call.ID,
					ToolName:   call.Name,
					ToolOutput: result,
				}},
			})
		}
		out.Flush()
	}

	if totPrompt+totCompletion > 0 {
		// End the turn with a blank line (R-blank-lines). The terminal
		// turn_end audit event is emitted by the deferred recorder above,
		// which also runs on error and cancellation so every turn — not just
		// successful ones — leaves one journal line.
		pad()
	}
	out.Flush()
	if hist != nil && !switched && turnError == nil {
		// Store the re-parsed turn plus the visible text for the next replay
		// check (R-prompt-cache).
		hist.store(key, base, document.Messages("# @assistant\n"+written.String()), document.VisibleLines(req.Transcript+"\n# @assistant\n"+written.String()), messages)
	}
	return nil
}
