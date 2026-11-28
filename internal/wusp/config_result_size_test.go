package wusp

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"strings"
	"testing"
)

// Full-schema benchmark fixtures fill every field at its declared maximum.
// The four fiber configuration exports now allow 15 MiB each, so using their
// maximum together would make the synthetic frame exceed the 16 MiB decoder
// safety limit. Large configuration transfer has a separate round-trip test.
func boundFiberConfigFixture(msg *Message) {
	for i := range msg.Fields {
		switch msg.Fields[i].Path {
		case WUSPOLTPrefix + "Config", WUSPOLTPrefix + "Network.Config",
			WUSPONUPrefix + "Config", WUSPONUPrefix + "Network.Config":
			msg.Fields[i].Val = String(strings.Repeat("x", 1024))
		}
	}
}

func TestFiberConfigResultFitsControlMessage(t *testing.T) {
	const exportBytes = 2 << 20
	for _, path := range []string{
		WUSPOLTPrefix + "Config",
		WUSPOLTPrefix + "Network.Config",
		WUSPONUPrefix + "Config",
		WUSPONUPrefix + "Network.Config",
	} {
		t.Run(path, func(t *testing.T) {
			msg := NewMessage()
			msg.Set(path, String(strings.Repeat("x", exportBytes)))
			if err := ValidateMessageFast(msg); err != nil {
				t.Fatalf("2 MiB configuration rejected by WUSP schema: %v", err)
			}
		})
	}
}

func TestBinaryONUConfigControlTransferTwoMiB(t *testing.T) {
	backup := make([]byte, 2<<20)
	if _, err := rand.Read(backup); err != nil {
		t.Fatal(err)
	}
	want := "wusp-base64:" + base64.StdEncoding.EncodeToString(backup)
	msg := NewMessage()
	msg.Set(WUSPONUPrefix+"Config", String(want))
	if err := ValidateMessageFast(msg); err != nil {
		t.Fatal(err)
	}
	encoded, err := EncodeMessage(msg)
	if err != nil {
		t.Fatal(err)
	}
	frames, err := FragmentUSPControlPayload(encoded, 42, WUSPMaxDatagramPayload)
	if err != nil {
		t.Fatal(err)
	}
	fragments := make([]USPControlFragment, 0, len(frames))
	for _, frame := range frames {
		fragment, ok, err := DecodeUSPControlFragment(frame)
		if err != nil || !ok {
			t.Fatalf("decode fragment: %v, ok=%v", err, ok)
		}
		fragments = append(fragments, fragment)
	}
	reassembled, err := ReassembleUSPControlFragments(fragments)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(reassembled, encoded) {
		t.Fatal("WUSP fragment reassembly changed encoded backup")
	}
	decoded, err := DecodeMessage(reassembled)
	if err != nil {
		t.Fatal(err)
	}
	value, ok := decoded.Get(WUSPONUPrefix + "Config")
	if !ok || value.AsString() != want {
		t.Fatal("WUSP round trip changed binary ONU backup")
	}
}
