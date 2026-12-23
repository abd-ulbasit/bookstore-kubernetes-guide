package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"
)

// silentBroker completes the AMQP handshake, answers the next len(replies)
// methods with them, and then reads without answering.
func silentBroker(t *testing.T, replies ...[]byte) (url string) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer func() { _ = c.Close() }()
		if _, err := io.ReadFull(c, make([]byte, 8)); err != nil { // "AMQP" 0 0 9 1
			return
		}
		// connection.start: version 0.9, no server properties, PLAIN, en_US.
		start := method(0, 10, 10, []byte("\x00\x09\x00\x00\x00\x00\x00\x00\x00\x05PLAIN\x00\x00\x00\x05en_US"))
		tune := method(0, 10, 30, make([]byte, 8)) // no limits, no heartbeat
		openOK := method(0, 10, 41, []byte{0})     // connection.open-ok
		for _, step := range []struct {
			read  int // frames to read before the reply
			reply []byte
		}{{0, start}, {1, tune}, {2, openOK}} {
			for range step.read {
				if readFrame(c) != nil {
					return
				}
			}
			if _, err := c.Write(step.reply); err != nil {
				return
			}
		}
		for _, r := range replies {
			if readFrame(c) != nil {
				return
			}
			if _, err := c.Write(r); err != nil {
				return
			}
		}
		for readFrame(c) == nil {
		}
	}()
	return "amqp://guest:guest@" + ln.Addr().String() + "/"
}

func method(channel, class, id uint16, args []byte) []byte {
	b := []byte{1} // a method frame
	b = binary.BigEndian.AppendUint16(b, channel)
	b = binary.BigEndian.AppendUint32(b, uint32(4+len(args)))
	b = binary.BigEndian.AppendUint16(b, class)
	b = binary.BigEndian.AppendUint16(b, id)
	return append(append(b, args...), 0xCE)
}

func readFrame(r io.Reader) error {
	head := make([]byte, 7)
	if _, err := io.ReadFull(r, head); err != nil {
		return err
	}
	_, err := io.CopyN(io.Discard, r, int64(binary.BigEndian.Uint32(head[3:]))+1)
	return err
}

// A broker that stops answering after the handshake must not hold Publish, or
// Close, past the time the context gives.
func TestPublishToASilentBrokerEnds(t *testing.T) {
	channelOK := method(1, 20, 11, make([]byte, 4))
	declareOK := method(1, 50, 11, append([]byte("\x06orders"), make([]byte, 8)...))
	for name, replies := range map[string][][]byte{
		"at channel.open":   nil,
		"at confirm.select": {channelOK, declareOK},
	} {
		t.Run(name, func(t *testing.T) {
			p := newPublisher(silentBroker(t, replies...), false, func() {})
			ctx, cancel := context.WithTimeout(t.Context(), 300*time.Millisecond)
			defer cancel()
			done := make(chan error, 1)
			go func() {
				err := p.Publish(ctx, nil)
				p.Close()
				done <- err
			}()
			select {
			case err := <-done:
				if err == nil {
					t.Fatal("publish to a silent broker succeeded")
				}
			case <-time.After(5 * time.Second):
				t.Fatal("publish was still blocked after 5s")
			}
		})
	}
}
