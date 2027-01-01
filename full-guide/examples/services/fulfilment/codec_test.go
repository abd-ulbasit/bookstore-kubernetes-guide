package main

import (
	"bytes"
	"strings"
	"testing"

	"go.temporal.io/sdk/converter"
)

func TestCodecHidesTheOrderAndOpensOnlyWithTheKey(t *testing.T) {
	c, err := newCodec(bytes.Repeat([]byte{1}, 32))
	if err != nil {
		t.Fatal(err)
	}
	dc := converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), c)
	sealed, err := dc.ToPayload(Input{Customer: "Ada Lovelace"})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(sealed.Data), "Ada") {
		t.Fatal("the name is readable in the payload")
	}
	var back Input
	if err := dc.FromPayload(sealed, &back); err != nil || back.Customer != "Ada Lovelace" {
		t.Fatalf("got %q, %v", back.Customer, err)
	}
	other, _ := newCodec(bytes.Repeat([]byte{2}, 32))
	if converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), other).FromPayload(sealed, &back) == nil {
		t.Fatal("another key opened it")
	}
}

// Runs started before the codec was turned on must still replay.
func TestCodecPassesPlainPayloadsThrough(t *testing.T) {
	c, _ := newCodec(bytes.Repeat([]byte{1}, 32))
	plain, _ := converter.GetDefaultDataConverter().ToPayload("hello")
	var got string
	dc := converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), c)
	if err := dc.FromPayload(plain, &got); err != nil || got != "hello" {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestCodecRefusesAShortKey(t *testing.T) {
	if _, err := newCodec([]byte("short")); err == nil {
		t.Fatal("want an error")
	}
}
