package stockwatch

import (
	"testing"

	"go.uber.org/goleak"
)

// Fails the package if any test leaves a goroutine behind.
func TestMain(m *testing.M) { goleak.VerifyTestMain(m) }
