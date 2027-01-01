//go:build rebuild

package ask

import (
	"testing"

	"bookstore.example/ask-books/internal/store"
)

var shelf = []store.Passage{
	{ID: 11, Text: "The Stork grabbed the Scarecrow by the arm and carried him back to the bank."},
	{ID: 22, Text: "Nothing was left of the old Witch but one silver shoe, which Dorothy cleaned and dried."},
}

func TestCiteNamesThePassageEachSentenceRestsOn(t *testing.T) {
	got := Cite("A silver shoe was left of the Witch. The Stork carried the Scarecrow to the bank.", shelf)
	if len(got) != 2 || got[0].Passage != 22 || got[1].Passage != 11 {
		t.Fatalf("got %+v", got)
	}
}

func TestCiteRefusesASentenceNoPassageSays(t *testing.T) {
	got := Cite("A silver shoe was left. Claim your refund at the front desk tomorrow.", shelf)
	if len(got) != 1 || got[0].Passage != 22 {
		t.Fatalf("got %+v", got)
	}
}

func TestCiteDoesNotCountSmallWords(t *testing.T) {
	// "the", "of" and "was" are in every passage and support nothing.
	if got := Cite("The king of the city was there with them.", shelf); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
}

func TestCiteRefusesAWrongNumber(t *testing.T) {
	p := []store.Passage{{ID: 3, Text: "The wave rose to a height of 23 feet above the spring tides."}}
	if got := Cite("The wave rose to a height of 90 feet.", p); len(got) != 0 {
		t.Fatalf("a changed number passed: %+v", got)
	}
}
