package consumer

import (
	"slices"
	"strconv"
	"strings"

	"github.com/twmb/franz-go/pkg/kgo"
)

func header(r *kgo.Record, key string) string {
	for _, h := range r.Headers {
		if h.Key == key {
			return string(h.Value)
		}
	}
	return ""
}

// distrust removes the origin.* and retry.* headers from a record that was not
// read from the retry topic. This program writes them there for itself. On any
// other topic they are input from whoever may write to it, who could otherwise
// choose the topic a replay writes to.
func distrust(r *kgo.Record, retryTopic string) {
	if retryTopic != "" && r.Topic == retryTopic {
		return
	}
	r.Headers = slices.DeleteFunc(r.Headers, func(h kgo.RecordHeader) bool {
		return strings.HasPrefix(h.Key, "origin.") || strings.HasPrefix(h.Key, "retry.")
	})
}

// origin is where the message first came from. A record that has been through
// a retry topic already says so in its headers; keep that answer.
func origin(r *kgo.Record) []kgo.RecordHeader {
	if header(r, "origin.topic") != "" {
		return slices.DeleteFunc(slices.Clone(r.Headers), func(h kgo.RecordHeader) bool {
			return h.Key != "origin.topic" && h.Key != "origin.partition" && h.Key != "origin.offset"
		})
	}
	return []kgo.RecordHeader{
		{Key: "origin.topic", Value: []byte(r.Topic)},
		{Key: "origin.partition", Value: []byte(strconv.Itoa(int(r.Partition)))},
		{Key: "origin.offset", Value: []byte(strconv.FormatInt(r.Offset, 10))},
	}
}

// deadLetter keeps the key and the payload byte for byte, says where the
// message was and what class of failure it met. It copies no other header and
// no error text: either can carry a token or a password.
//
// The payload is still the payload. Give the dead letter topic the same access
// rules and retention thought as the topic it came from.
func deadLetter(topic string, r *kgo.Record, class string, attempts int) *kgo.Record {
	return &kgo.Record{Topic: topic, Key: r.Key, Value: r.Value, Headers: append(origin(r),
		kgo.RecordHeader{Key: "error.class", Value: []byte(class)},
		kgo.RecordHeader{Key: "attempts", Value: []byte(strconv.Itoa(attempts))},
	)}
}
