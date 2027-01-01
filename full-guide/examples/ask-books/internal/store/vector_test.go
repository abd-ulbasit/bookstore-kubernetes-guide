package store

import "testing"

func TestVectorText(t *testing.T) {
	if got := Vector([]float32{0.5, -1, 0}); got != "[0.5,-1,0]" {
		t.Fatal(got)
	}
}
