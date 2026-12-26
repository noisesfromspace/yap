// yap — LLM backend for the yap Neovim plugin.
//
// The Neovim buffer is the conversation; this binary is the provider
// client and agent loop. It reads a JSON request on stdin and streams the
// assistant reply to stdout as plain text, interleaved with yap:tool
// blocks when the model calls tools. Errors go to stderr with exit 1.
//
// Usage:
//
//	yap send --provider NAME --model MODEL < request.json
//	yap serve                     # persistent backend per session buffer
//	yap lsp                       # language server for session transcripts
//	yap login [METHOD]            # sign in with a subscription plan (no API key)
//	yap models                    # list configured providers/models
//	yap tools                     # list compiled-in tool names
//	yap guard                     # list the compiled-in static guard rules (JSON)
//
// request.json: {"messages":[{"role":"system|user|assistant","content":"..."}]}
//
// Providers live in ~/.config/yap/settings.json; model pricing is the
// committed catalog in agent/price. Tools are Go files in agent/tools
// (R-compiled-tools); providers work via the GoAI adapter (R-goai-adapter).
package main

import (
	"boers.email/yap/agent/auth"
	"boers.email/yap/agent/config"
	"boers.email/yap/agent/llm/goai"
	"boers.email/yap/agent/lsp"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/turn"
	"boers.email/yap/agent/wire"
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
)

func main() {
	defer turn.CloseMCP()
	// SIGTERM/SIGINT (e.g. the process being killed, or a buffer unload)
	// terminate the persistent backend. Kill tracked local tool process
	// groups as well; one handler serves every turn. A user stop() does not
	// signal the process — it cancels the in-flight turn over the protocol,
	// keeping the backend and its tool state alive.
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sig
		wire.KillAll()
		turn.CloseMCP()
		fmt.Fprintln(os.Stderr, "interrupted")
		os.Exit(1)
	}()
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: yap send --provider NAME --model MODEL < request.json\n       yap serve | lsp | models | tools | guard | login [METHOD]")
		os.Exit(2)
	}

	switch os.Args[1] {
	case "send":
		fs := flag.NewFlagSet("send", flag.ExitOnError)
		provider := fs.String("provider", "", "provider name from settings.json")
		model := fs.String("model", "", "model name")
		_ = fs.Parse(os.Args[2:]) // ExitOnError: Parse exits on bad flags
		if *provider == "" || *model == "" {
			fmt.Fprintln(os.Stderr, "send: --provider and --model are required")
			os.Exit(2)
		}
		if err := turn.Send(*provider, *model, os.Stdin, os.Stdout); err != nil {
			turn.CloseMCP()
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
	case "serve":
		if err := serve(os.Stdin, os.Stdout); err != nil {
			turn.CloseMCP()
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
	case "lsp":
		if err := lsp.Serve(os.Stdin, os.Stdout); err != nil {
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
	case "login":
		// One method today, so `yap login` defaults to it; with more than one
		// the method must be named explicitly.
		method := ""
		if len(os.Args) > 2 {
			method = os.Args[2]
		}
		if method == "" {
			if ms := auth.Methods(); len(ms) == 1 {
				method = ms[0]
			} else {
				fmt.Fprintf(os.Stderr, "usage: yap login <%s>\n", strings.Join(ms, "|"))
				os.Exit(2)
			}
		}
		if err := auth.Login(context.Background(), method, os.Stderr); err != nil {
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
	case "models":
		// `yap models --json` carries each combo's price and context window
		// for the frontend's picker and its cost guard; the plain list stays
		// the steady interface for the LSP and shell users.
		list := config.List
		if len(os.Args) > 2 && os.Args[2] == "--json" {
			list = config.ListJSON
		}
		if err := list(); err != nil {
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
	case "tools":
		// Print the compiled-in tool names (sorted, one per line) so the
		// frontend can render a session's `tools` allowlist in frontmatter.
		for _, t := range tools.All() {
			fmt.Println(t.Name)
		}
	case "guard":
		// Print the compiled-in static guard rules as one JSON array so the
		// frontend's guard board can render them without recompiling.
		out, err := json.Marshal(tools.Rules())
		if err != nil {
			fmt.Fprintln(os.Stderr, "yap:", err)
			os.Exit(1)
		}
		fmt.Println(string(out))
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n", os.Args[1])
		os.Exit(2)
	}
}

// serveRequest is the `turn` record's top level: the turn.Request payload
// plus the provider/model and protocol version.
type serveRequest struct {
	turn.Request
	Provider string `json:"provider"`
	Model    string `json:"model"`
	V        int    `json:"v"`
	// Highest approval ID already in the session's audit log; seeds the
	// per-process counter so IDs stay unique across serve restarts.
	ApprovalSeq uint64 `json:"approval_seq,omitempty"`
}

// wireError maps a Go error onto the structured error object a turn_complete
// frame carries. A CodedError (request/params problem) keeps its code;
// everything else is an internal error.
func wireError(err error) *wire.WireError {
	if err == nil {
		return nil
	}
	var ce wire.CodedError
	if errors.As(err, &ce) {
		return &wire.WireError{Code: ce.Code, Message: ce.Error()}
	}
	code, data := goai.Classify(err)
	return &wire.WireError{Code: code, Message: err.Error(), Data: data}
}

// A turn polls its one-slot update channel at each model boundary. Keep the
// latest model and steer independently when both arrive before that boundary.
type boundaryUpdate struct {
	steer    string
	provider string
	model    string
	hasSteer bool
}

func pushBoundaryUpdate(ch chan boundaryUpdate, u boundaryUpdate) {
	u.hasSteer = u.provider == ""
	select {
	case pending := <-ch:
		if u.provider == "" {
			u.provider, u.model = pending.provider, pending.model
		} else if pending.hasSteer {
			u.steer, u.hasSteer = pending.steer, true
		}
	default:
	}
	ch <- u
}

type boundaryQueue struct {
	updates chan boundaryUpdate
	steer   string
	model   turn.Boundary
}

func (q *boundaryQueue) poll() turn.Boundary {
	for {
		select {
		case u := <-q.updates:
			if u.provider != "" {
				q.model = turn.Boundary{Provider: u.provider, Model: u.model}
			}
			if u.hasSteer || u.provider == "" {
				q.steer = u.steer // empty steer cancels a pending steer
			}
		default:
			b := q.model
			b.Steer = q.steer
			q.model = turn.Boundary{}
			q.steer = ""
			return b
		}
	}
}

// emitTerminal closes one turn after all of its text and audit frames. A
// cancelled turn is a stop rather than an error and leaves serve running.
func emitTerminal(err error) {
	if errors.Is(err, context.Canceled) {
		wire.EmitTurnCancelled()
		return
	}
	werr := wireError(err)
	if werr != nil {
		// Run already emitted turn_end (with usage); keep the classified
		// failure durable as an audit event before the terminal frame.
		wire.EmitEvent(map[string]any{"type": "error", "code": werr.Code, "message": werr.Message})
	}
	wire.EmitTurnComplete(err == nil, werr)
}

// serveQueueCapacity bounds complete turn records waiting behind the active
// turn. The reader never emits a terminal frame: an invalid record has no
// request identity, and a terminal would otherwise close the active Lua turn.
const serveQueueCapacity = 16

func serveLog(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "yap serve: "+format+"\n", args...)
}

// serve runs the persistent per-session backend: it keeps tool state (MCP
// connections, background jobs) across turns and frames all Go→Lua traffic on
// one stdout channel (R-framed-stream).
func serve(in io.Reader, out io.Writer) error {
	tools.SubagentReplies = make(map[string]chan tools.SubagentReply)
	tools.SubagentProgresses = make(map[string]chan tools.SubagentProgress)
	tools.NewSubagentStop()
	wire.ApprovalReplies = make(chan wire.ApprovalReply, 1)
	defer func() {
		tools.SubagentReplies = nil
		tools.SubagentProgresses = nil
		tools.SubagentStop = nil
		wire.ApprovalReplies = nil
	}()
	oldOut := wire.SetFrameWriter(out)
	defer wire.SetFrameWriter(oldOut)
	requests := make(chan []byte, serveQueueCapacity)
	readErr := make(chan error, 1)

	// Mid-turn injections: a channel the currently-running turn polls for
	// steering messages and model switches. Scoped to one turn at a time —
	// an injection arriving while no turn is running is dropped, because the
	// frontend only sends one while its buffer is streaming and degrades a
	// missed steer into a follow-up turn itself.
	var updateMu sync.Mutex
	var updateCh chan boundaryUpdate

	// A graceful stop leaves the current model step and its tool calls intact.
	// Only the next model step is suppressed; the turn context is reserved for
	// hard cancellation (e.g. backend shutdown).
	var stopMu sync.Mutex
	var stopRequested bool

	go func() {
		scanner := bufio.NewScanner(in)
		scanner.Buffer(make([]byte, 4096), 16*1024*1024)
		for scanner.Scan() {
			line := append([]byte(nil), scanner.Bytes()...)
			var envelope struct {
				Type string `json:"type"`
			}
			if err := json.Unmarshal(line, &envelope); err != nil {
				serveLog("malformed serve record: %v", err)
				continue
			}
			switch envelope.Type {
			case "subagent_result", "subagent_progress", "approval_result", "steer", "model", "cancel":
				var reply struct {
					Type     string `json:"type"`
					Text     string `json:"text"`
					Provider string `json:"provider"`
					Model    string `json:"model"`
					tools.SubagentReply
				}
				if json.Unmarshal(line, &reply) != nil {
					continue
				}
				switch reply.Type {
				case "subagent_result":
					// Dispatch by request ID. Late and out-of-order replies (a
					// child that finished after its parent timed out, or a
					// future parallel child) land in their own channel or are
					// dropped, without blocking the stdin reader.
					tools.DeliverSubagentReply(reply.SubagentReply)
				case "subagent_progress":
					var sp tools.SubagentProgress
					_ = json.Unmarshal(line, &sp)
					tools.DeliverSubagentProgress(sp)
				case "approval_result":
					var ar wire.ApprovalReply
					_ = json.Unmarshal(line, &ar)
					select {
					case wire.ApprovalReplies <- ar:
					default:
					}
				case "steer":
					updateMu.Lock()
					ch := updateCh
					updateMu.Unlock()
					if ch != nil {
						pushBoundaryUpdate(ch, boundaryUpdate{steer: reply.Text}) // empty text cancels
					}
				case "model":
					updateMu.Lock()
					ch := updateCh
					updateMu.Unlock()
					if ch != nil {
						pushBoundaryUpdate(ch, boundaryUpdate{provider: reply.Provider, model: reply.Model})
					}
				case "cancel":
					stopMu.Lock()
					stopRequested = true
					stopMu.Unlock()
					// Unblock every waiting delegation on cancel.
					tools.BroadcastSubagentStop()
				}
			case "turn":
				select {
				case requests <- line:
				default:
					serveLog("too many pending turns (capacity %d)", serveQueueCapacity)
				}
			default:
				serveLog("unexpected serve record type %q", envelope.Type)
			}
		}
		readErr <- scanner.Err()
		close(requests)
	}()

	// Native history for this session's buffer (R-prompt-cache).
	var native turn.NativeHistory

	for line := range requests {
		var req serveRequest
		err := json.Unmarshal(line, &req)
		if err != nil {
			err = wire.CodedError{Code: wire.CodeParse, Err: err}
		} else if req.V != 1 {
			err = wire.CodedError{Code: wire.CodeInvalidReq, Err: fmt.Errorf("unsupported protocol version %d (want 1)", req.V)}
		} else if req.Provider == "" || req.Model == "" {
			err = wire.CodedError{Code: wire.CodeInvalidParam, Err: fmt.Errorf("provider and model are required")}
		} else {
			wire.SeedApprovalSeq(req.ApprovalSeq)
			updateMu.Lock()
			updateCh = make(chan boundaryUpdate, 1)
			ch := updateCh
			updateMu.Unlock()
			queue := boundaryQueue{updates: ch}
			stopMu.Lock()
			stopRequested = false
			stopMu.Unlock()
			shouldStop := func() bool {
				stopMu.Lock()
				defer stopMu.Unlock()
				return stopRequested
			}
			// Fresh stop channel per turn.
			tools.NewSubagentStop()
			err = turn.RunCached(context.Background(), req.Provider, req.Model, req.Request, wire.TextWriter(), queue.poll, shouldStop, &native)
			updateMu.Lock()
			if updateCh == ch {
				updateCh = nil
			}
			updateMu.Unlock()
		}
		emitTerminal(err)
	}
	return <-readErr
}
