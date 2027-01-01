package ask

import (
	"strings"

	"bookstore.example/ask-books/internal/store"
)

// Sentence is one sentence of an answer and the passage it rests on.
type Sentence struct {
	Text    string
	Passage int64 // the ID of that passage, 0 for none
}

// Cite is yours to write ("Rebuild it" in chapter 12.28). For each sentence of
// the answer, name the passage it rests on; leave out a sentence that rests on
// none. As shipped it names no passage and refuses nothing.
func Cite(answer string, passages []store.Passage) []Sentence {
	return []Sentence{{Text: strings.TrimSpace(answer)}}
}
