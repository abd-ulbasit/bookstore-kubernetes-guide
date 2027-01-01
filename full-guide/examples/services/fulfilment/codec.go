package main

import (
	"crypto/aes"
	"crypto/cipher"
	"errors"
	"fmt"
	"os"

	commonpb "go.temporal.io/api/common/v1"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/converter"
	"go.temporal.io/sdk/temporal"
)

// encryptedEncoding marks a payload this codec wrote. A payload without it is
// passed through, so that runs started before the codec still replay.
const encryptedEncoding = "binary/encrypted"

// codec encrypts every payload before it leaves the process. The server stores
// and returns bytes it cannot read.
type codec struct{ aead cipher.AEAD }

func newCodec(key []byte) (*codec, error) {
	if len(key) != 32 {
		return nil, fmt.Errorf("the codec key must be 32 bytes, got %d", len(key))
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	// The random nonce is chosen and stored by the AEAD itself.
	aead, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil, err
	}
	return &codec{aead}, nil
}

func (c *codec) Encode(payloads []*commonpb.Payload) ([]*commonpb.Payload, error) {
	out := make([]*commonpb.Payload, len(payloads))
	for i, p := range payloads {
		plain, err := p.Marshal()
		if err != nil {
			return nil, err
		}
		out[i] = &commonpb.Payload{
			Metadata: map[string][]byte{converter.MetadataEncoding: []byte(encryptedEncoding)},
			Data:     c.aead.Seal(nil, nil, plain, nil),
		}
	}
	return out, nil
}

func (c *codec) Decode(payloads []*commonpb.Payload) ([]*commonpb.Payload, error) {
	out := make([]*commonpb.Payload, len(payloads))
	for i, p := range payloads {
		if string(p.Metadata[converter.MetadataEncoding]) != encryptedEncoding {
			out[i] = p
			continue
		}
		plain, err := c.aead.Open(nil, nil, p.Data, nil)
		if err != nil {
			return nil, errors.New("payload does not open with this key")
		}
		out[i] = &commonpb.Payload{}
		if err := out[i].Unmarshal(plain); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// withCodec turns encryption on when a key file is mounted. Failure messages and
// stack traces are not payloads, so the failure converter has to be told too.
func withCodec(o client.Options, keyFile string) (client.Options, error) {
	if keyFile == "" {
		return o, nil
	}
	key, err := os.ReadFile(keyFile)
	if err != nil {
		return o, err
	}
	c, err := newCodec(key)
	if err != nil {
		return o, err
	}
	o.DataConverter = converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), c)
	o.FailureConverter = temporal.NewDefaultFailureConverter(temporal.DefaultFailureConverterOptions{
		DataConverter:          o.DataConverter,
		EncodeCommonAttributes: true,
	})
	return o, nil
}
