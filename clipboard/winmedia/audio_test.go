package winmedia

import (
	"bytes"
	"context"
	"math"
	"testing"
)

// No audio device is opened. Fixtures consist only of constants and ramps.
func mix(tag, channels, rate, depth int, extended bool) []byte {
	b := make([]byte, 18)
	le.PutUint16(b, uint16(tag))
	le.PutUint16(b[2:], uint16(channels))
	le.PutUint32(b[4:], uint32(rate))
	le.PutUint32(b[8:], uint32(rate*channels*depth/8))
	le.PutUint16(b[12:], uint16(channels*depth/8))
	le.PutUint16(b[14:], uint16(depth))
	if extended {
		le.PutUint16(b, 0xfffe)
		le.PutUint16(b[16:], 22)
		b = append(b, byte(depth), 0, 0, 0, 0, 0, byte(tag), 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113)
	}
	return b
}
func TestInvalidWaveFormats(t *testing.T) {
	ext := mix(3, 2, 48000, 32, true)
	for _, p := range [][]byte{nil, ext[:17], ext[:39], mix(9, 2, 48000, 32, false), mix(3, 2, 44100, 24, false), mix(1, 0, 44100, 16, false), mix(1, 9, 44100, 16, true), mix(1, 2, 0, 16, true), mix(1, 2, 48000, 8, true)} {
		if _, err := parseMix(p); err != errFormat {
			t.Fatal("invalid format accepted")
		}
	}
	for _, off := range []int{12, 16, 18, 20, 26, 39} {
		bad := bytes.Clone(ext)
		bad[off] ^= 0xff
		if off == 16 {
			bad[off] = 0
		}
		if _, err := parseMix(bad); err != errFormat {
			t.Fatalf("invalid format accepted at offset %d", off)
		}
	}
}
func TestMixToPCM(t *testing.T) {
	for _, tc := range []struct {
		tag, depth  int
		data        []byte
		left, right int16
	}{
		{1, 16, []byte{0, 128, 255, 127}, -32768, 32767},
		{1, 24, []byte{0, 0, 192, 0, 0, 64}, -16384, 16384},
		{1, 32, []byte{0, 0, 0, 192, 0, 0, 0, 64}, -16384, 16384},
		{3, 32, []byte{0, 0, 0, 191, 0, 0, 0, 63}, -16384, 16384},
		{3, 32, []byte{0, 0, 0, 192, 0, 0, 0, 64}, -32768, 32767},
		{3, 32, []byte{0, 0, 128, 127, 0, 0, 192, 127}, 0, 0},
	} {
		for _, extended := range []bool{false, true} {
			f, err := parseMix(mix(tc.tag, 2, 48000, tc.depth, extended))
			if err != nil {
				t.Fatal(err)
			}
			v := f.stereo(tc.data)
			if int16(pcm(v.left)) != tc.left || int16(pcm(v.right)) != tc.right {
				t.Fatalf("bad samples %v", v)
			}
		}
	}
	f, _ := parseMix(mix(1, 1, 44100, 16, false))
	if v := f.stereo([]byte{255, 127}); v.left != v.right || v.left < .99 {
		t.Fatal("mono not duplicated")
	}
	ext := mix(3, 6, 48000, 32, true)
	le.PutUint32(ext[20:], 0x3f)
	f, err := parseMix(ext)
	if err != nil {
		t.Fatal(err)
	}
	samples := make([]byte, 24)
	le.PutUint32(samples[8:], math.Float32bits(1))
	if v := f.stereo(samples); v.left <= 0 || v.left != v.right {
		t.Fatal("center channel lost")
	}
	for i := 0; i < 6; i++ {
		le.PutUint32(samples[i*4:], math.Float32bits(1))
	}
	if v := f.stereo(samples); math.Abs(1-v.left) > 1e-6 || v.left != v.right {
		t.Fatal("downmix gain")
	}
}

func TestResampleStreaming(t *testing.T) {
	for _, rate := range []int{8000, 16000, 44100, 48000, 88200, 96000, 192000, 384000} {
		f, err := parseMix(mix(1, 2, rate, 16, true))
		if err != nil {
			t.Fatal(err)
		}
		in := make([]byte, rate*4)
		for i := 0; i < rate; i++ {
			le.PutUint16(in[i*4:], uint16(i))
			le.PutUint16(in[i*4+2:], uint16(2*i))
		}
		convert := func(limit int) []byte {
			var out []byte
			c := converter{format: f}
			for i := 0; i < rate; i += limit {
				n := min(limit, rate-i)
				if !c.consume(context.Background(), in[i*4:(i+n)*4], n, func(p []byte) bool {
					if len(p) != 3840 {
						t.Fatal("wrong packet size")
					}
					out = append(out, p...)
					return true
				}) {
					t.Fatal("unexpected cancellation")
				}
			}
			if len(out) != 48000*4 || len(c.data) != 0 || c.phase != 0 {
				t.Fatalf("clock drift %d => %d", rate, len(out)/4)
			}
			return out
		}
		whole := convert(rate)
		pieces := convert(173)
		if !bytes.Equal(whole, pieces) {
			t.Fatalf("broken boundary at %d Hz", rate)
		}
		if rate == 48000 && !bytes.Equal(whole, in) {
			t.Fatal("altered native 48K PCM")
		}
	}
}

func TestSilenceDrainAndStop(t *testing.T) {
	f, _ := parseMix(mix(1, 2, 48000, 16, false))
	c := converter{format: f}
	var out [][]byte
	emit := func(p []byte) bool { out = append(out, p); return true }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if !c.consume(ctx, nil, 960, emit) || len(out) != 1 || !bytes.Equal(out[0], make([]byte, packetBytes)) {
		t.Fatal("silent packet")
	}
	if !c.consume(ctx, []byte{1, 2, 3, 4}, 1, emit) || !c.flush(ctx, emit) || !c.flush(ctx, emit) || len(out) != 2 || !bytes.Equal(out[1][:4], []byte{1, 2, 3, 4}) || !bytes.Equal(out[1][4:], make([]byte, packetBytes-4)) {
		t.Fatal("drain")
	}
	if c.consume(ctx, []byte{1}, 1, emit) {
		t.Fatal("short payload")
	}
	if c.consume(ctx, nil, 960, func(p []byte) bool { return false }) {
		t.Fatal("rejected packet")
	}
	cancel()
	if c.consume(ctx, nil, 960, emit) || len(out) != 2 {
		t.Fatal("sent after cancellation")
	}
}
