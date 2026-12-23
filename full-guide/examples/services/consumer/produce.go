package consumer

import (
	"context"
	"fmt"
	"math/rand/v2"
	"time"

	"github.com/twmb/franz-go/pkg/kgo"
)

// Load describes the events to publish.
type Load struct {
	Count, Keys int
	HotShare    float64 // part of the events that go to the one key "cust-hot"
	Release     int     // which producer release encodes them
	Rate        int     // events a second; 0 is as fast as possible
	Prefix      string  // event ids are Prefix-N
	Customer    string  // set: every event is for this customer
}

// Produce publishes the events. The key is the customer, so Kafka keeps the
// order of one customer's events.
func Produce(ctx context.Context, brokers []string, topic string, l Load) (map[int32]int, error) {
	client, err := kgo.NewClient(kgo.SeedBrokers(brokers...))
	if err != nil {
		return nil, err
	}
	defer client.Close()
	start := time.Now()
	var records []*kgo.Record
	perPartition := map[int32]int{}
	for i := range l.Count {
		customer := fmt.Sprintf("cust-%d", i%max(1, l.Keys))
		if rand.Float64() < l.HotShare {
			customer = "cust-hot"
		}
		if l.Customer != "" {
			customer = l.Customer
		}
		id := fmt.Sprintf("%s-%d", l.Prefix, i)
		r := &kgo.Record{Topic: topic, Key: []byte(customer), Value: Encode(l.Release, id, customer, 100)}
		if l.Rate == 0 {
			records = append(records, r)
			continue
		}
		time.Sleep(time.Until(start.Add(time.Duration(i) * time.Second / time.Duration(l.Rate))))
		got, err := client.ProduceSync(ctx, r).First()
		if err != nil {
			return nil, err
		}
		perPartition[got.Partition]++
	}
	for _, res := range client.ProduceSync(ctx, records...) {
		if res.Err != nil {
			return nil, res.Err
		}
		perPartition[res.Record.Partition]++
	}
	return perPartition, nil
}
