package turn

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
	"testing"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

func TestParallelAuditScrubsNestedJSONWithoutChangingExecution(t *testing.T) {
	const name = "audit_nested_json_test_tool"
	const synthetic = "synthetic-audit-password"
	input, err := json.Marshal(map[string]string{
		"path":    "config.json",
		"content": `{"password":"` + synthetic + `","label":"kept"}`,
	})
	if err != nil {
		t.Fatal(err)
	}
	received := make(chan string, 2)
	if err := tools.RegisterRaw(name, "audit test", json.RawMessage(`{"type":"object"}`), func(raw json.RawMessage) (string, string, error) {
		received <- string(raw)
		return "done", "", nil
	}); err != nil {
		t.Fatal(err)
	}
	defer tools.UnregisterPrefix(name)
	calls := []llm.ToolCall{
		{ID: "a", Name: name, Input: input},
		{ID: "b", Name: name, Input: input},
	}
	var frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	defer wire.SetFrameWriter(old)
	runParallelRound(calls, 2, false, io.Discard)
	for range calls {
		if got := <-received; got != string(input) {
			t.Fatalf("execution arguments changed: %s", got)
		}
	}
	count := 0
	for _, line := range strings.Split(strings.TrimSpace(frames.String()), "\n") {
		var frame struct {
			Event struct {
				Type string `json:"type"`
				Args string `json:"args"`
			} `json:"event"`
		}
		if err := json.Unmarshal([]byte(line), &frame); err != nil {
			t.Fatal(err)
		}
		if frame.Event.Type != "tool_call" {
			continue
		}
		count++
		if strings.Contains(frame.Event.Args, synthetic) || !strings.Contains(frame.Event.Args, "[REDACTED]") {
			t.Fatalf("audit leaked nested password: %s", frame.Event.Args)
		}
		var args map[string]string
		if err := json.Unmarshal([]byte(frame.Event.Args), &args); err != nil {
			t.Fatal(err)
		}
		var content map[string]string
		if err := json.Unmarshal([]byte(args["content"]), &content); err != nil {
			t.Fatal(err)
		}
		if args["path"] != "config.json" || content["label"] != "kept" || content["password"] != "[REDACTED]" {
			t.Fatalf("unexpected audit arguments: %s", frame.Event.Args)
		}
	}
	if count != len(calls) {
		t.Fatalf("got %d audit calls, want %d", count, len(calls))
	}
}
