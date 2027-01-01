package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/converter"
	"go.temporal.io/sdk/temporal"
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

// A failure message is not a payload. Without EncodeCommonAttributes the name
// in it would reach the server in the clear.
func TestCodecHidesTheFailureMessage(t *testing.T) {
	keyFile := filepath.Join(t.TempDir(), "key")
	if err := os.WriteFile(keyFile, bytes.Repeat([]byte{1}, 32), 0o600); err != nil {
		t.Fatal(err)
	}
	o, err := withCodec(client.Options{}, keyFile)
	if err != nil {
		t.Fatal(err)
	}
	f := o.FailureConverter.ErrorToFailure(temporal.NewNonRetryableApplicationError("card declined for Ada Lovelace", errDeclined, nil))
	stored, err := f.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(stored, []byte("Ada")) {
		t.Fatal("the name is readable in the failure")
	}
}

func TestCodecRefusesAShortKey(t *testing.T) {
	if _, err := newCodec([]byte("short")); err == nil {
		t.Fatal("want an error")
	}
}
