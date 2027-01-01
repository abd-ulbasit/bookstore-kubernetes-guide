package split

import (
	"strings"
	"testing"
)

func TestWordsKeepsSentencesWhole(t *testing.T) {
	text := "One two three. Four five six.\n\nSeven\neight nine. Ten."
	got := Words(text, 6)
	want := []string{"One two three. Four five six.", "Seven eight nine. Ten."}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("got %q", got)
	}
}

func TestWordsCutsASentenceLongerThanThePassage(t *testing.T) {
	got := Words("a b c d e f g.", 3)
	if strings.Join(got, "|") != "a b c|d e f|g." {
		t.Fatalf("got %q", got)
	}
}

func TestWordsLosesNothing(t *testing.T) {
	text := "Mr. Field said so. \"Really?\" Yes!\n\n   \n\nThe end."
	for _, n := range []int{1, 4, 100} {
		got := strings.Join(Words(text, n), " ")
		if Normalise(got) != Normalise(text) {
			t.Fatalf("size %d: %q", n, got)
		}
	}
}

func TestBookDropsTheLicence(t *testing.T) {
	got := Book("licence\n*** START OF THE EBOOK ***\nthe book\n*** END OF THE EBOOK ***\nmore licence")
	if strings.TrimSpace(got) != "the book" || Book("plain") != "plain" {
		t.Fatalf("got %q", got)
	}
}
