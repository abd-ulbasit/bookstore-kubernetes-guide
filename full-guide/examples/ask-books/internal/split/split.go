// Package split cuts a document into passages.
package split

import (
	"fmt"
	"regexp"
	"strings"
)

// Version names the cutting rule. Every passage row carries it with the
// passage size: change the rule and the old rows are no longer comparable with
// the new ones, even at the same size.
func Version(words int) string { return fmt.Sprintf("sentences-v1/%d", words) }

// Normalise collapses all white space, so that a quote from a book matches the
// same words however the lines were wrapped.
func Normalise(s string) string { return strings.Join(strings.Fields(s), " ") }

// A sentence ends at . ! or ? when a capital letter or a quote follows. That
// is wrong about "Mr. Field". The two halves stay together only while they fit
// one passage: at a passage boundary they are cut apart, and a quote that spans
// the cut is then in no passage.
var sentenceEnd = regexp.MustCompile(`[.!?]["']? ["'A-Z\[]`)

// Words packs whole sentences into passages of at most n words. A sentence
// longer than that is cut.
func Words(text string, n int) []string {
	var passages, current []string
	flush := func() {
		if len(current) > 0 {
			passages = append(passages, strings.Join(current, " "))
			current = nil
		}
	}
	for _, sentence := range sentences(text) {
		words := strings.Fields(sentence)
		if len(current)+len(words) > n {
			flush()
		}
		for len(words) > n {
			passages = append(passages, strings.Join(words[:n], " "))
			words = words[n:]
		}
		current = append(current, words...)
	}
	flush()
	return passages
}

// sentences splits at blank lines and then at sentence ends.
func sentences(text string) []string {
	var out []string
	for _, paragraph := range strings.Split(strings.ReplaceAll(text, "\r", ""), "\n\n") {
		p := Normalise(paragraph)
		start := 0
		for _, m := range sentenceEnd.FindAllStringIndex(p, -1) {
			// m ends one byte into the next sentence, and starts at the stop.
			cut := m[1] - 2
			out = append(out, p[start:cut])
			start = cut + 1
		}
		if p[start:] != "" {
			out = append(out, p[start:])
		}
	}
	return out
}

// Book returns the text between the markers of a Project Gutenberg file, and
// any other text unchanged. The licence around a book is not part of it.
func Book(text string) string {
	if _, after, ok := strings.Cut(text, "*** START OF"); ok {
		if _, body, ok := strings.Cut(after, "\n"); ok {
			text = body
		}
	}
	body, _, _ := strings.Cut(text, "*** END OF")
	return body
}
