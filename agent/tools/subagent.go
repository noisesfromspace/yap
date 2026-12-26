package tools

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"boers.email/yap/agent/wire"
)

// Each outstanding delegation owns its reply channel and its progress
// channel. The serve stdin reader dispatches by ID, so late and out-of-order
// replies cannot reach another call, and one delegation's liveness signals
// never leak into another. These maps are installed by serve; nil means no
// serve process is present (yap send, unit tests), in which case the subagent
// tool fails fast instead of waiting for a reply that can never arrive.
var SubagentReplies map[string]chan SubagentReply
var SubagentProgresses map[string]chan SubagentProgress
var subagentMu sync.Mutex

// SubagentStop is closed by a graceful turn cancel to abort every waiting
// delegation. A nil channel blocks forever, which is correct when no serve
// process is installed (yap send, unit tests).
var SubagentStop chan struct{}
var subagentStopMu sync.Mutex

// NewSubagentStop installs a fresh stop channel for a new turn.
func NewSubagentStop() {
	subagentStopMu.Lock()
	SubagentStop = make(chan struct{})
	subagentStopMu.Unlock()
}

// BroadcastSubagentStop closes the current stop channel until the next turn.
func BroadcastSubagentStop() {
	subagentStopMu.Lock()
	defer subagentStopMu.Unlock()
	if SubagentStop == nil {
		SubagentStop = make(chan struct{})
	}
	select {
	case <-SubagentStop:
	default:
		close(SubagentStop)
	}
}

// SubagentStopChan returns the current stop channel.
func SubagentStopChan() <-chan struct{} {
	subagentStopMu.Lock()
	defer subagentStopMu.Unlock()
	return SubagentStop
}

func DeliverSubagentReply(reply SubagentReply) {
	subagentMu.Lock()
	ch := SubagentReplies[reply.ID]
	subagentMu.Unlock()
	if ch != nil {
		select {
		case ch <- reply:
		default:
		}
	}
}

// DeliverSubagentProgress routes a liveness signal to the delegation waiting
// on that child. The frontend sends these as the child works, so the tool can
// reset its inactivity deadline — or suspend it while the child is parked on a
// human approval. Dropping on a full channel is fine: progress is advisory,
// and the next signal refreshes the clock.
func DeliverSubagentProgress(p SubagentProgress) {
	subagentMu.Lock()
	ch := SubagentProgresses[p.ID]
	subagentMu.Unlock()
	if ch != nil {
		select {
		case ch <- p:
		default:
		}
	}
}

type SubagentReply struct {
	ID     string `json:"id"`
	Path   string `json:"path,omitempty"`
	Result string `json:"result,omitempty"`
}

// SubagentProgress is a liveness signal from the frontend. Status is one of
// "tool" (a child tool started), "output" (streamed bytes arrived), "text"
// (the child model is generating) or "approval" (the child is parked on a
// human approval). The tool uses it only to keep its inactivity deadline
// honest; the bytes and labels stay on the frontend and never reach the
// parent model's context.
type SubagentProgress struct {
	ID     string `json:"id"`
	Status string `json:"status"`
}

var subagentID atomic.Uint64
var subagentWait = 30 * time.Minute

// subagentInactivityWait is how long a delegation waits for any sign of child
// progress before giving up. Reset on each progress signal, suspended while
// the child waits for a human approval. A var so tests can shorten it.
var subagentInactivityWait = 3 * time.Minute

type subagentArgs struct {
	System string   `json:"system" jsonschema:"description=the child's system prompt, written for this task"`
	Name   string   `json:"name,omitempty" jsonschema:"description=display name for the child in the session picker; defaults to subagent"`
	Model  string   `json:"model,omitempty" jsonschema:"description=provider/model combo the child runs on; omitted to use the parent's combo (use the models tool to list combos)"`
	Task   string   `json:"task" jsonschema:"description=task for the subagent; include relevant decisions and constraints because children do not inherit parent history"`
	Tools  []string `json:"tools" jsonschema:"description=tools the child may use; choose for this task (e.g. read/search/glob for research; add sessions for relevant history; add bash/edit/write only when needed); cannot include subagent"`
}

var subagentToolName = regexp.MustCompile(`^[a-zA-Z0-9_-]+$`)

// ValidateSubagentTools checks a delegation against the calling turn's effective
// allowlist.
func ValidateSubagentTools(raw json.RawMessage, parent *[]string) error {
	var a subagentArgs
	if err := json.Unmarshal(raw, &a); err != nil {
		return fmt.Errorf("invalid subagent arguments: %w", err)
	}
	return validateSubagentTools(a.Tools, parent)
}

func validateSubagentTools(names []string, parent *[]string) error {
	if len(names) == 0 {
		return fmt.Errorf("subagent requires a nonempty tools list chosen by the caller")
	}
	permitted := map[string]bool{}
	if parent != nil {
		for _, name := range *parent {
			permitted[name] = true
		}
	}
	seen := map[string]bool{}
	for _, name := range names {
		if !subagentToolName.MatchString(name) || name == "subagent" || seen[name] {
			return fmt.Errorf("invalid subagent tool %q", name)
		}
		if parent != nil && !permitted[name] {
			return fmt.Errorf("subagent tool %q is not permitted by the parent", name)
		}
		seen[name] = true
	}
	return nil
}

func init() {
	Register("subagent", "Delegate a task to a child session. Write a system prompt for the child's role and constraints, and give it a separate task; optionally name it for the picker. The child does not inherit parent history: brief it on relevant decisions and constraints, and give session paths or search terms when history matters. The calling model must choose a nonempty tools list for this task. Choose only names the child needs (read/search/glob for research; add sessions for relevant history; add bash/edit/write when needed). Delegation cannot grant the subagent tool or tools outside the parent's effective allowlist. The child still uses normal approvals and sandboxing. Returns the child's answer and session path; waits up to 30 minutes, but gives up earlier if the child stops making progress, and on timeout or cancellation still reports the child session path so its work stays recoverable.", func(a *subagentArgs) (string, string, error) {
		if SubagentReplies == nil {
			return "", "", fmt.Errorf("subagent requires yap serve")
		}
		if strings.TrimSpace(a.System) == "" {
			return "", "", fmt.Errorf("subagent requires a system prompt")
		}
		if err := validateSubagentTools(a.Tools, nil); err != nil {
			return "", "", err
		}
		id := fmt.Sprintf("%d", subagentID.Add(1))
		stop := SubagentStopChan()
		ch := make(chan SubagentReply, 2)
		pch := make(chan SubagentProgress, 16)
		subagentMu.Lock()
		SubagentReplies[id] = ch
		SubagentProgresses[id] = pch
		subagentMu.Unlock()
		defer func() {
			subagentMu.Lock()
			delete(SubagentReplies, id)
			delete(SubagentProgresses, id)
			subagentMu.Unlock()
		}()
		subagentStopMu.Lock()
		select {
		case <-stop:
			subagentStopMu.Unlock()
			return "", "", fmt.Errorf("subagent cancelled")
		case <-wire.TurnContext().Done():
			subagentStopMu.Unlock()
			return "", "", fmt.Errorf("subagent cancelled")
		default:
		}
		wire.EmitSubagentRequest(id, a.Name, a.System, a.Model, a.Task, a.Tools)
		subagentStopMu.Unlock()
		// Two deadlines: a hard cap on the whole delegation, and an
		// inactivity deadline that resets on every sign of child progress.
		hard := time.NewTimer(subagentWait)
		defer hard.Stop()
		inactivity := time.NewTimer(subagentInactivityWait)
		defer inactivity.Stop()
		resetInactivity := func() {
			if !inactivity.Stop() {
				select {
				case <-inactivity.C:
				default:
				}
			}
			inactivity.Reset(subagentInactivityWait)
		}
		suspended := false
		path := ""
		link := func() string {
			if path == "" {
				return " (child session was not confirmed)"
			}
			return " Session: [" + path + "](" + path + ")"
		}
		for {
			select {
			case reply := <-ch:
				if reply.Path != "" {
					path = reply.Path
					resetInactivity() // the child was spawned: that is progress
				}
				if reply.Result != "" {
					return reply.Result, "", nil
				}
			case p := <-pch:
				if p.Status == "approval" {
					// Waiting on a human is not stalling: suspend the clock.
					if !suspended {
						if !inactivity.Stop() {
							select {
							case <-inactivity.C:
							default:
							}
						}
						suspended = true
					}
				} else {
					if suspended {
						suspended = false
					}
					resetInactivity()
				}
			case <-wire.TurnContext().Done():
				// Hard cancellation (backend shutdown).
				return "", "", fmt.Errorf("subagent cancelled;%s", link())
			case <-stop:
				// Graceful stop: the frontend is stopping the child, so stop
				// waiting and let the turn end as cancelled.
				return "", "", fmt.Errorf("subagent cancelled;%s", link())
			case <-inactivity.C:
				wire.EmitEvent(map[string]any{"type": "subagent_timeout", "id": id, "reason": "inactivity"})
				return "", "", fmt.Errorf("subagent timed out after %s without progress;%s", subagentInactivityWait, link())
			case <-hard.C:
				wire.EmitEvent(map[string]any{"type": "subagent_timeout", "id": id})
				return "", "", fmt.Errorf("subagent timed out after %s;%s", subagentWait, link())
			}
		}
	})
	// No static gate: delegation is inert — the child's own tool calls
	// (the bash rule list above all) carry the gates.
}
