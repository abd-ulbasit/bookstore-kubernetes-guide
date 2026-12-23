package main

import (
	"context"
	"errors"
	"log/slog"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
)

const queueName = "orders"

var errNacked = errors.New("the broker refused the message")

// publisher keeps one connection and one channel in confirm mode, and builds
// new ones on the first publish after either is lost.
type publisher struct {
	url     string
	dialPer bool // the fault: a connection for every message, no confirm
	onDial  func()

	lock chan struct{} // a mutex whose wait a context can end
	conn *amqp.Connection
	ch   *amqp.Channel
}

func newPublisher(url string, dialPer bool, onDial func()) *publisher {
	return &publisher{url: url, dialPer: dialPer, onDial: onDial, lock: make(chan struct{}, 1)}
}

// dial connects and declares the queue, within the time ctx has left.
func (p *publisher) dial(ctx context.Context) (*amqp.Connection, *amqp.Channel, error) {
	timeout := 5 * time.Second
	if deadline, ok := ctx.Deadline(); ok {
		timeout = time.Until(deadline)
	}
	p.onDial()
	conn, err := amqp.DialConfig(p.url, amqp.Config{Dial: amqp.DefaultDial(timeout)})
	if err != nil {
		return nil, nil, err
	}
	// DialConfig's deadline ends with the handshake, and the calls below take
	// no context. Closing the connection is what ends them at ctx's end.
	stop := context.AfterFunc(ctx, func() { _ = conn.CloseDeadline(time.Now()) })
	defer stop()
	ch, err := conn.Channel()
	if err == nil {
		_, err = ch.QueueDeclare(queueName, true, false, false, false, nil)
	}
	if err != nil {
		_ = conn.Close()
		return nil, nil, err
	}
	return conn, ch, nil
}

func (p *publisher) channel(ctx context.Context) (*amqp.Channel, error) {
	select {
	case p.lock <- struct{}{}:
		defer func() { <-p.lock }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if p.ch != nil && !p.ch.IsClosed() {
		return p.ch, nil
	}
	p.drop()
	conn, ch, err := p.dial(ctx)
	if err != nil {
		return nil, err
	}
	// Confirm takes no context either.
	stop := context.AfterFunc(ctx, func() { _ = conn.CloseDeadline(time.Now()) })
	defer stop()
	if err := ch.Confirm(false); err != nil {
		_ = conn.Close()
		return nil, err
	}
	p.conn, p.ch = conn, ch
	return ch, nil
}

func (p *publisher) drop() {
	if p.conn != nil {
		_ = p.conn.CloseDeadline(time.Now().Add(time.Second))
		p.conn, p.ch = nil, nil
	}
}

func (p *publisher) Close() {
	p.lock <- struct{}{}
	defer func() { <-p.lock }()
	p.drop()
}

// Publish returns nil only when the broker has confirmed the message.
func (p *publisher) Publish(ctx context.Context, body []byte) (err error) {
	ctx, span := tracer.Start(ctx, "publish orders", trace.WithSpanKind(trace.SpanKindProducer),
		trace.WithAttributes(attribute.String("messaging.system.name", "rabbitmq"),
			attribute.String("messaging.destination.name", queueName)))
	defer func() {
		if err != nil {
			span.SetStatus(codes.Error, errClass(err))
		}
		span.End()
	}()

	// The trace context travels in the message headers.
	headers := amqp.Table{}
	otel.GetTextMapPropagator().Inject(ctx, amqpCarrier(headers))
	msg := amqp.Publishing{
		ContentType: "application/json", DeliveryMode: amqp.Persistent,
		Headers: headers, Body: body,
	}

	if p.dialPer {
		conn, ch, err := p.dial(ctx)
		if err != nil {
			return err
		}
		defer func() { _ = conn.Close() }()
		return ch.PublishWithContext(ctx, "", queueName, false, false, msg)
	}

	ch, err := p.channel(ctx)
	if err != nil {
		return err
	}
	confirm, err := ch.PublishWithDeferredConfirmWithContext(ctx, "", queueName, false, false, msg)
	if err != nil {
		return err
	}
	acked, err := confirm.WaitContext(ctx)
	if err != nil {
		return err
	}
	if !acked {
		return errNacked
	}
	return nil
}

// amqpCarrier lets the propagator read and write AMQP headers.
type amqpCarrier amqp.Table

var _ propagation.TextMapCarrier = amqpCarrier{}

func (c amqpCarrier) Get(k string) string { v, _ := c[k].(string); return v }
func (c amqpCarrier) Set(k, v string)     { c[k] = v }
func (c amqpCarrier) Keys() []string {
	keys := make([]string, 0, len(c))
	for k := range c {
		keys = append(keys, k)
	}
	return keys
}

// consume handles order events until ctx ends, reconnecting after a loss.
func consume(ctx context.Context, url string, log *slog.Logger) {
	p := newPublisher(url, false, func() {})
	for ctx.Err() == nil {
		if err := consumeOnce(ctx, p, log); err != nil && ctx.Err() == nil {
			log.Warn("consume", "error_class", errClass(err))
			select {
			case <-ctx.Done():
			case <-time.After(time.Second):
			}
		}
	}
}

func consumeOnce(ctx context.Context, p *publisher, log *slog.Logger) error {
	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	conn, ch, err := p.dial(dctx)
	cancel()
	if err != nil {
		return err
	}
	defer func() { _ = conn.Close() }()
	if err := ch.Qos(16, 0, false); err != nil {
		return err
	}
	msgs, err := ch.ConsumeWithContext(ctx, queueName, "", false, false, false, false, nil)
	if err != nil {
		return err
	}
	for m := range msgs {
		// One message, one handler and an internal queue, so the sender's
		// context is the parent here. The OpenTelemetry messaging conventions
		// default to a link, which also works for batches.
		mctx := otel.GetTextMapPropagator().Extract(ctx, amqpCarrier(m.Headers))
		mctx, span := tracer.Start(mctx, "process orders", trace.WithSpanKind(trace.SpanKindConsumer),
			trace.WithAttributes(attribute.String("messaging.system.name", "rabbitmq")))
		log.InfoContext(mctx, "order event received")
		err := m.Ack(false)
		span.End()
		if err != nil {
			return err
		}
	}
	return errors.New("delivery channel closed")
}
