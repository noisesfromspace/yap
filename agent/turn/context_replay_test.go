package turn

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"boers.email/yap/agent/config"
	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/llm"
)

func TestNativeHistoryRequestContextDoesNotSurviveNextSend(t *testing.T) {
	for _, nextContext := range []string{"", "replacement context"} {
		t.Run("next="+nextContext, func(t *testing.T) {
			testutil.WriteConfig(t, `"mock": {"base_url": "http://127.0.0.1:1/v1", "api_key_env": "YAP_TEST_KEY"}`)
			t.Setenv("YAP_TEST_KEY", "k")
			model := &textOnlyModel{}
			oldFactory := providerFactory
			providerFactory = func(string, config.Provider) (llm.Provider, error) { return textOnlyProvider{model}, nil }
			defer func() { providerFactory = oldFactory }()
			noBoundary := func() Boundary { return Boundary{} }
			hist := &NativeHistory{}
			transcript := "# @user\ngo\n"
			for i, tail := range []string{"", "transient old context", nextContext} {
				var out bytes.Buffer
				if err := RunCached(context.Background(), "mock", "m1", Request{Transcript: transcript, Context: tail}, &out, noBoundary, nil, hist); err != nil {
					t.Fatal(err)
				}
				if i == 0 && len(hist.native) == 0 {
					t.Fatal("context-free turn did not populate history")
				}
				if i == 1 && len(hist.native) != 0 {
					t.Fatal("context-bearing turn retained native history")
				}
				msgs := model.params[i].Messages
				var allText strings.Builder
				for _, msg := range msgs {
					for _, part := range msg.Content {
						allText.WriteString(part.Text)
					}
				}
				if i == 1 && !strings.Contains(allText.String(), tail) {
					t.Fatal("current context was not sent")
				}
				if i == 2 {
					if strings.Contains(allText.String(), "transient old context") {
						t.Fatal("previous request's invisible context replayed")
					}
					last := msgs[len(msgs)-1]
					want := "next"
					if tail != "" {
						want += "\n\n" + tail
					}
					if len(last.Content) != 1 || last.Content[0].Text != want {
						t.Fatalf("next user message = %#v, want %q", last, want)
					}
				}
				transcript += "\n# @assistant\n" + strings.TrimRight(out.String(), "\n") + "\n\n# @user\nnext\n"
			}
		})
	}
}
