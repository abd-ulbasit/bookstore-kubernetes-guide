package ask

import (
	"crypto/sha256"
	"embed"
	"fmt"
	"strings"

	"bookstore.example/ask-books/internal/store"
)

//go:embed prompts
var prompts embed.FS

// Prompt is one versioned file: the system message, a line "---", and the
// template of the user message.
type Prompt struct {
	// Version is the file's name and the start of its digest, so that a
	// trace tells apart two files that share a name.
	Version      string
	system, user string
}

// LoadPrompt reads prompts/NAME.txt.
func LoadPrompt(name string) (Prompt, error) {
	raw, err := prompts.ReadFile("prompts/" + name + ".txt")
	if err != nil {
		return Prompt{}, fmt.Errorf("no prompt %q", name)
	}
	system, user, ok := strings.Cut(string(raw), "\n---\n")
	if !ok {
		return Prompt{}, fmt.Errorf("prompt %s has no --- line", name)
	}
	return Prompt{fmt.Sprintf("%s-%x", name, sha256.Sum256(raw))[:len(name)+9], system, user}, nil
}

// Render puts the passages and the question into the template in one pass, so
// that a passage holding "{question}" stays as it is. A passage cannot close
// the fence around the passages. That stops one trick and not the others:
// the model reads the words either way.
func (p Prompt) Render(question string, passages []store.Passage) (system, user string) {
	var b strings.Builder
	for i, passage := range passages {
		// Until none is left: removing one tag can join the pieces of another.
		text := passage.Text
		for strings.Contains(text, "</passages>") {
			text = strings.ReplaceAll(text, "</passages>", "")
		}
		fmt.Fprintf(&b, "[%d] %s\n", i+1, text)
	}
	return p.system, strings.NewReplacer("{passages}", b.String(), "{question}", question).Replace(p.user)
}
