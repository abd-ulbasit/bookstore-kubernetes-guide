package consumer

import (
	"time"

	"github.com/twmb/franz-go/pkg/kgo"
)

// Delayed retry through a second topic is the chapter's "Rebuild it" exercise.
// As shipped, both functions do nothing, and a message that keeps failing goes
// to the dead letter topic after its attempts in place. See rebuild/.

// retryLater returns the record to publish to the retry topic, or false when
// the message has had all its rounds and belongs in the dead letter topic.
func retryLater(r *kgo.Record, cfg Retry, attempts int, now time.Time) (*kgo.Record, bool) {
	return nil, false
}

// notBefore is the earliest time a record may be processed.
func notBefore(r *kgo.Record) time.Time {
	return time.Time{}
}
