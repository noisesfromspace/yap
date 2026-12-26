package document

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"

	"boers.email/yap/agent/render"
)

type fixture struct {
	Name        string    `json:"name"`
	Prose       *string   `json:"prose,omitempty"`
	Text        string    `json:"text"`
	Headings    []Heading `json:"headings"`
	Regions     []Region  `json:"regions"`
	Frontmatter int       `json:"frontmatter"`
}

func TestTranscriptContract(t *testing.T) {
	b, err := os.ReadFile("../../tests/transcript_cases.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []fixture
	if err = json.Unmarshal(b, &cases); err != nil {
		t.Fatal(err)
	}
	for _, c := range cases {
		t.Run(c.Name, func(t *testing.T) {
			if c.Prose != nil {
				checkRenderedProse(t, *c.Prose, c.Text)
			}
			got := Parse(c.Text)
			if !reflect.DeepEqual(got.Headings, c.Headings) || !reflect.DeepEqual(got.Regions, c.Regions) || got.Frontmatter != c.Frontmatter {
				t.Fatalf("got headings=%+v regions=%+v frontmatter=%d", got.Headings, got.Regions, got.Frontmatter)
			}
		})
	}
}

// checkRenderedProse exercises every two-chunk split and byte-at-a-time streaming.
func checkRenderedProse(t *testing.T, prose, want string) {
	t.Helper()
	check := func(chunks []string) {
		t.Helper()
		var buf bytes.Buffer
		buf.WriteString("# @assistant\n")
		p := render.NewProseEscaper(bufio.NewWriter(&buf))
		assertStructure := func() {
			t.Helper()
			d := Parse(buf.String())
			if !reflect.DeepEqual(d.Headings, []Heading{{Role: "assistant", Line: 1}}) || len(d.Regions) != 0 {
				t.Fatalf("rendered prose gained structure: headings=%+v regions=%+v", d.Headings, d.Regions)
			}
		}
		for _, chunk := range chunks {
			p.WriteString(chunk)
			assertStructure()
		}
		p.Flush()
		assertStructure()
		if buf.String() != want {
			t.Fatalf("rendered prose: got %q, want %q", buf.String(), want)
		}
		messages := Messages(buf.String())
		if len(messages) != 1 || messages[0].Role != "assistant" || !strings.Contains(messages[0].Content, "# @system") {
			t.Fatalf("cold replay changed assistant provenance: %+v", messages)
		}
	}
	for split := 0; split <= len(prose); split++ {
		check([]string{prose[:split], prose[split:]})
	}
	check(strings.Split(prose, ""))
}

func TestMarkerLineClassification(t *testing.T) {
	text := strings.Join([]string{
		"# @user",
		"```markdown",
		"<!-- yap:thinking",
		"-->",
		"<!-- /yap:tool -->",
		"<!-- yap:event {} -->",
		"<!-- yap:tool {} -->",
		"```",
		"<!-- /yap:tool -->",
		"<!-- yap:event {} -->",
	}, "\n")
	doc := Parse(text)
	if len(doc.Regions) != 0 {
		t.Fatalf("standalone markers gained regions: %+v", doc.Regions)
	}
	if want := map[int]bool{9: true, 10: true}; !reflect.DeepEqual(doc.markerLines, want) {
		t.Fatalf("marker lines = %v, want %v", doc.markerLines, want)
	}
}

func BenchmarkParseTranscript(b *testing.B) {
	text := "---\ntitle: benchmark\n---\n"
	for i := 0; i < 1000; i++ {
		text += "# @user\nQuestion\n# @assistant\nAnswer\n<!-- yap:tool {} -->\nresult\n<!-- /yap:tool -->\n"
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		Parse(text)
	}
}

// realisticTranscript builds a session-shaped document: frontmatter, then
// alternating user/assistant turns with a fenced tool region per reply.
func realisticTranscript(turns int) string {
	var sb strings.Builder
	sb.WriteString("---\ntitle: bench\nprovider: openai\nmodel: m1\n---\n")
	for i := 0; i < turns; i++ {
		sb.WriteString("# @user\n")
		fmt.Fprintf(&sb, "Investigate the session parser and navigation for issue %d.\n", i)
		sb.WriteString("\n# @assistant\n")
		fmt.Fprintf(&sb, "<!-- yap:tool {\"id\":\"t%d\",\"name\":\"read\",\"arguments\":{\"path\":\"/tmp/x\"}} -->\n", i)
		sb.WriteString("Here is a representative result line with some prose to parse.\n```\n")
		fmt.Fprintf(&sb, "def f(x):\n    return x + %d\n```\n<!-- /yap:tool -->\n\n", i)
	}
	return sb.String()
}

func BenchmarkParseRealistic(b *testing.B) {
	for _, turns := range []int{1000, 5000, 10000} {
		text := realisticTranscript(turns)
		b.Run(fmt.Sprintf("turns=%d", turns), func(b *testing.B) {
			b.SetBytes(int64(len(text)))
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				Parse(text)
			}
		})
	}
}
