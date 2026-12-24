package consumer

import (
	"testing"

	"github.com/twmb/franz-go/pkg/kgo"
)

func TestDeadLetterKeepsMessageAndOriginOnly(t *testing.T) {
	r := &kgo.Record{Topic: "orders", Partition: 2, Offset: 41, Key: []byte("cust-1"), Value: []byte("{}"),
		Headers: []kgo.RecordHeader{{Key: "authorization", Value: []byte("Bearer secret")}}}
	d := deadLetter("orders.dlq", r, "schema", 1)
	if d.Topic != "orders.dlq" || string(d.Key) != "cust-1" || string(d.Value) != "{}" {
		t.Fatalf("got %+v", d)
	}
	for key, want := range map[string]string{"origin.topic": "orders", "origin.partition": "2", "origin.offset": "41", "error.class": "schema", "attempts": "1", "authorization": ""} {
		if got := header(d, key); got != want {
			t.Errorf("header %s = %q, want %q", key, got, want)
		}
	}
	// Failing again from a retry topic keeps the first origin.
	d.Topic, d.Partition, d.Offset = "orders.retry", 0, 7
	again := deadLetter("orders.dlq", d, "temporary", 3)
	if header(again, "origin.topic") != "orders" || header(again, "origin.offset") != "41" || len(again.Headers) != 5 {
		t.Fatalf("got %+v", again.Headers)
	}
}

func TestForgedOriginOnTheSourceTopicIsIgnored(t *testing.T) {
	for _, retryTopic := range []string{"", "orders.retry"} {
		r := &kgo.Record{Topic: "orders", Partition: 2, Offset: 41, Headers: []kgo.RecordHeader{
			{Key: "origin.topic", Value: []byte("payouts")},
			{Key: "origin.offset", Value: []byte("0")},
			{Key: "retry.round", Value: []byte("99")},
		}}
		distrust(r, retryTopic)
		d := deadLetter("orders.dlq", r, "schema", 1)
		if header(d, "origin.topic") != "orders" || header(d, "origin.offset") != "41" || header(d, "retry.round") != "" {
			t.Fatalf("retry topic %q: got %+v", retryTopic, d.Headers)
		}
	}
}

func TestReplayRefusesATopicThatIsNotASource(t *testing.T) {
	for origin, want := range map[string]bool{"orders": true, "payouts": false, "": false} {
		r := &kgo.Record{Headers: []kgo.RecordHeader{{Key: "origin.topic", Value: []byte(origin)}}}
		if _, ok := target(r, []string{"orders", ""}); ok != want {
			t.Errorf("origin %q: allowed = %v, want %v", origin, ok, want)
		}
	}
}
