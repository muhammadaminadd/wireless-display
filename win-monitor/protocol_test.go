package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/jpeg"
	"testing"
)

func TestNormalizeAddress(t *testing.T) {
	cases := map[string]string{
		"192.168.1.10":       "192.168.1.10:48901",
		"192.168.1.10:50000": "192.168.1.10:50000",
		"  10.0.0.5  ":       "10.0.0.5:48901",
		"":                   "",
	}
	for in, want := range cases {
		if got := NormalizeAddress(in); got != want {
			t.Fatalf("NormalizeAddress(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestFrameRoundTripAndDecodeBGRA(t *testing.T) {
	// Create a small test image (pure red)
	src := image.NewRGBA(image.Rect(0, 0, 64, 32))
	for y := 0; y < 32; y++ {
		for x := 0; x < 64; x++ {
			src.SetRGBA(x, y, color.RGBA{R: 240, G: 20, B: 10, A: 255})
		}
	}

	var jpegBuf bytes.Buffer
	if err := jpeg.Encode(&jpegBuf, src, &jpeg.Options{Quality: 90}); err != nil {
		t.Fatalf("jpeg.Encode failed: %v", err)
	}
	jpegBytes := jpegBuf.Bytes()

	// Build HPMF packet identical to mac-sender
	var pkt bytes.Buffer
	pkt.WriteString(FrameMagic)
	_ = binary.Write(&pkt, binary.BigEndian, uint32(len(jpegBytes)))
	_ = binary.Write(&pkt, binary.BigEndian, uint16(64))
	_ = binary.Write(&pkt, binary.BigEndian, uint16(32))
	pkt.Write(jpegBytes)

	raw, err := ReadFrame(bufio.NewReader(&pkt))
	if err != nil {
		t.Fatalf("ReadFrame failed: %v", err)
	}
	if raw.Width != 64 || raw.Height != 32 {
		t.Fatalf("unexpected dimensions: %dx%d", raw.Width, raw.Height)
	}

	decoded, err := DecodeJPEGToBGRA(raw.JPEG, nil)
	if err != nil {
		t.Fatalf("DecodeJPEGToBGRA failed: %v", err)
	}
	if decoded.Width != 64 || decoded.Height != 32 || len(decoded.BGRA) != 64*32*4 {
		t.Fatalf("unexpected decoded frame: %dx%d len=%d", decoded.Width, decoded.Height, len(decoded.BGRA))
	}

	// Verify BGRA ordering for red pixel (B low, G low, R high, A=255)
	b, g, r, a := decoded.BGRA[0], decoded.BGRA[1], decoded.BGRA[2], decoded.BGRA[3]
	if r < 200 || g > 60 || b > 60 || a != 255 {
		t.Fatalf("unexpected BGRA pixel for red image: B=%d G=%d R=%d A=%d", b, g, r, a)
	}
}
