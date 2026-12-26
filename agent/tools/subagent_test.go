package tools

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"boers.email/yap/agent/wire"
)

// resetSubagentGlobals swaps the subagent package state for one test and
// returns a restore function. Every test that runs the subagent tool must use
// it: the tool registers into all four maps/channels and the counters.
func resetSubagentGlobals() func() {
	oldReplies, oldProgress := SubagentReplies, SubagentProgresses
	oldWait, oldInactivity := subagentWait, subagentInactivityWait
	oldID := subagentID.Load()
	oldStop := SubagentStop
	NewSubagentStop()
	SubagentReplies = make(map[string]chan SubagentReply)
	SubagentProgresses = make(map[string]chan SubagentProgress)
	subagentID.Store(0)
	return func() {
		SubagentReplies, SubagentProgresses = oldReplies, oldProgress
		subagentWait, subagentInactivityWait = oldWait, oldInactivity
		subagentID.Store(oldID)
		SubagentStop = oldStop
	}
}

func TestSubagentToolSubset(t *testing.T) {
	restricted := []string{"subagent", "read", "mcp_example", "mcp_example_query"}
	empty := []string{}
	for _, tc := range []struct {
		name   string
		parent *[]string
		tools  []string
		want   string
	}{
		{"bash escalation", &restricted, []string{"bash"}, "not permitted by the parent"},
		{"MCP escalation", &restricted, []string{"mcp_other_query"}, "not permitted by the parent"},
		{"loader is not a group", &restricted, []string{"mcp_example_delete"}, "not permitted by the parent"},
		{"empty parent", &empty, []string{"read"}, "not permitted by the parent"},
		{"subset", &restricted, []string{"read", "mcp_example_query"}, ""},
		{"loader subset", &restricted, []string{"mcp_example"}, ""},
		{"unrestricted runtime name", nil, []string{"mcp_future_query"}, ""},
		{"nested delegation", nil, []string{"subagent"}, "invalid subagent tool"},
		{"duplicate", nil, []string{"read", "read"}, "invalid subagent tool"},
		{"empty list", nil, []string{}, "nonempty tools list"},
		{"invalid name", nil, []string{"read,write"}, "invalid subagent tool"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			raw, err := json.Marshal(subagentArgs{System: "Scout", Task: "look", Tools: tc.tools})
			if err != nil {
				t.Fatal(err)
			}
			err = ValidateSubagentTools(raw, tc.parent)
			if tc.want == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("wanted %q, got %v", tc.want, err)
			}
		})
	}
}

func TestSubagentRequiresSystem(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	tool, _ := Get("subagent")
	for _, args := range []string{
		`{"agent":"scout","task":"test","tools":["read"]}`,
		`{"system":"  ","task":"test","tools":["read"]}`,
	} {
		_, _, err := tool.Run([]byte(args))
		if err == nil || (!strings.Contains(err.Error(), "system prompt") && !strings.Contains(err.Error(), "missing property 'system'")) {
			t.Fatalf("%s: expected missing-system error, got %v", args, err)
		}
	}
}

func TestSubagentTimeout(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = time.Millisecond
	subagentInactivityWait = time.Second
	tool, ok := Get("subagent")
	if !ok {
		t.Fatal("subagent tool missing")
	}
	_, _, err := tool.Run([]byte(`{"system":"Scout agent","task":"test","tools":["read"]}`))
	if err == nil || !strings.Contains(err.Error(), "timed out") {
		t.Fatalf("expected timeout, got %v", err)
	}
}

func TestSubagentTimeoutKeepsPath(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = 250 * time.Millisecond
	subagentInactivityWait = time.Second
	tool, _ := Get("subagent")
	done := make(chan error, 1)
	go func() {
		_, _, err := tool.Run([]byte(`{"system":"Scout agent","task":"test","tools":["read"]}`))
		done <- err
	}()
	// id 1 is the first request after the reset. Deliver the path a few times
	// so the delivery after the reply channel is registered is kept; duplicate
	// path-only frames are harmless (the waiter ignores empty results).
	for i := 0; i < 20; i++ {
		DeliverSubagentReply(SubagentReply{ID: "1", Path: "/tmp/child.md"})
		time.Sleep(5 * time.Millisecond)
	}
	err := <-done
	if err == nil || !strings.Contains(err.Error(), "timed out") || !strings.Contains(err.Error(), "/tmp/child.md") {
		t.Fatalf("timeout should keep the child path, got %v", err)
	}
}

func TestSubagentInactivityTimeout(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = time.Second
	subagentInactivityWait = 40 * time.Millisecond
	tool, _ := Get("subagent")
	_, _, err := tool.Run([]byte(`{"system":"Scout agent","task":"test","tools":["read"]}`))
	if err == nil || !strings.Contains(err.Error(), "without progress") {
		t.Fatalf("expected inactivity timeout, got %v", err)
	}
}

func TestSubagentProgressResetsDeadline(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = time.Second
	subagentInactivityWait = 80 * time.Millisecond
	tool, _ := Get("subagent")
	done := make(chan error, 1)
	go func() {
		_, _, err := tool.Run([]byte(`{"system":"Scout agent","task":"test","tools":["read"]}`))
		done <- err
	}()
	// Keep the child "alive" well past the 80ms inactivity window; without the
	// reset the inactivity clock would fire almost immediately.
	start := time.Now()
	for time.Since(start) < 300*time.Millisecond {
		DeliverSubagentProgress(SubagentProgress{ID: "1", Status: "tool"})
		time.Sleep(10 * time.Millisecond)
	}
	err := <-done
	if time.Since(start) < 280*time.Millisecond {
		t.Fatalf("inactivity fired too early (%v): progress did not reset the deadline", time.Since(start))
	}
	if err == nil || !strings.Contains(err.Error(), "without progress") {
		t.Fatalf("expected inactivity timeout after progress stopped, got %v", err)
	}
}

func TestSubagentApprovalSuspendsInactivity(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = 300 * time.Millisecond
	subagentInactivityWait = 50 * time.Millisecond
	tool, _ := Get("subagent")
	done := make(chan error, 1)
	go func() {
		_, _, err := tool.Run([]byte(`{"system":"Scout agent","task":"test","tools":["read"]}`))
		done <- err
	}()
	// Deliver approval repeatedly so at least one lands after registration.
	// With the clock suspended, only the hard cap can fire.
	for i := 0; i < 8; i++ {
		DeliverSubagentProgress(SubagentProgress{ID: "1", Status: "approval"})
		time.Sleep(5 * time.Millisecond)
	}
	err := <-done
	if err == nil || strings.Contains(err.Error(), "without progress") {
		t.Fatalf("approval should suspend the inactivity clock, got %v", err)
	}
	if !strings.Contains(err.Error(), "timed out after") {
		t.Fatalf("expected the hard deadline, got %v", err)
	}
}

func TestSubagentModelForwarded(t *testing.T) {
	var buf bytes.Buffer
	oldWriter := wire.SetFrameWriter(&buf)
	restore := resetSubagentGlobals()
	defer func() {
		wire.SetFrameWriter(oldWriter)
		restore()
	}()
	subagentWait = time.Millisecond
	subagentInactivityWait = time.Second
	tool, _ := Get("subagent")
	_, _, _ = tool.Run([]byte(`{"system":"Scout agent","model":"openai/gpt-5-mini","task":"t","tools":["read","mcp_example_query"]}`))
	if ev := buf.String(); !strings.Contains(ev, `"type":"subagent_request"`) ||
		!strings.Contains(ev, `"model":"openai/gpt-5-mini"`) ||
		!strings.Contains(ev, `"tools":["read","mcp_example_query"]`) {
		t.Fatalf("per-call model not forwarded to the request event: %q", ev)
	}
}

func TestSubagentSystemForwarded(t *testing.T) {
	var buf bytes.Buffer
	oldWriter := wire.SetFrameWriter(&buf)
	restore := resetSubagentGlobals()
	defer func() {
		wire.SetFrameWriter(oldWriter)
		restore()
	}()
	subagentWait = time.Millisecond
	subagentInactivityWait = time.Second
	tool, _ := Get("subagent")
	_, _, _ = tool.Run([]byte(`{"system":"Investigate the bug","name":"investigator","task":"t","tools":["read"]}`))
	if ev := buf.String(); !strings.Contains(ev, `"type":"subagent_request"`) ||
		!strings.Contains(ev, `"system":"Investigate the bug"`) ||
		!strings.Contains(ev, `"name":"investigator"`) {
		t.Fatalf("inline system/name not forwarded to the request event: %q", ev)
	}
}

func TestSubagentLateStarterAfterStop(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = 50 * time.Millisecond
	var out bytes.Buffer
	oldWriter := wire.SetFrameWriter(&out)
	defer wire.SetFrameWriter(oldWriter)
	tool, _ := Get("subagent")
	args := []byte(`{"system":"Late child","task":"t","tools":["read"]}`)
	BroadcastSubagentStop()
	BroadcastSubagentStop()
	_, _, err := tool.Run(args)
	if err == nil || !strings.Contains(err.Error(), "cancelled") {
		t.Fatalf("late starter should cancel, got %v", err)
	}
	if out.Len() != 0 {
		t.Fatalf("cancelled call emitted frames: %s", out.String())
	}
	if len(SubagentReplies) != 0 || len(SubagentProgresses) != 0 {
		t.Fatal("cancelled call leaked delegation channels")
	}
	NewSubagentStop()
	subagentWait = time.Millisecond
	subagentInactivityWait = time.Second
	_, _, err = tool.Run(args)
	if err == nil || !strings.Contains(err.Error(), "timed out") || !strings.Contains(out.String(), `"type":"subagent_request"`) {
		t.Fatalf("new turn should allow requests: err=%v frames=%s", err, out.String())
	}
}

func TestSubagentAlreadyCancelledContextEmitsNoRequest(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	subagentWait = 50 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	wire.SetTurnContext(ctx)
	defer wire.SetTurnContext(context.Background())
	var out bytes.Buffer
	oldWriter := wire.SetFrameWriter(&out)
	defer wire.SetFrameWriter(oldWriter)
	tool, _ := Get("subagent")
	_, _, err := tool.Run([]byte(`{"system":"Late child","task":"t","tools":["read"]}`))
	if err == nil || !strings.Contains(err.Error(), "cancelled") || out.Len() != 0 {
		t.Fatalf("cancelled context: err=%v frames=%s", err, out.String())
	}
}

func TestSubagentStopBroadcast(t *testing.T) {
	restore := resetSubagentGlobals()
	defer restore()
	NewSubagentStop()
	defer func() { SubagentStop = nil }()
	subagentWait = 2 * time.Second
	subagentInactivityWait = 2 * time.Second
	tool, _ := Get("subagent")
	done := make(chan error, 2)
	for _, args := range []string{
		`{"system":"A","task":"t","tools":["read"]}`,
		`{"system":"B","task":"t","tools":["read"]}`,
	} {
		go func(args string) {
			_, _, err := tool.Run([]byte(args))
			done <- err
		}(args)
	}
	// Wait for both delegations to register, then broadcast the stop.
	deadline := time.Now().Add(2 * time.Second)
	for {
		subagentMu.Lock()
		n := len(SubagentReplies)
		subagentMu.Unlock()
		if n == 2 || time.Now().After(deadline) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	BroadcastSubagentStop()
	for i := 0; i < 2; i++ {
		err := <-done
		if err == nil || !strings.Contains(err.Error(), "cancelled") {
			t.Fatalf("expected cancel, got %v", err)
		}
	}
}
