package winmedia

import (
	"bytes"
	"context"
	"encoding/binary"
	"math"
	"math/bits"
)

const (
	sampleRate = 48000
	// 20ms, 2 channels, signed 16-bit little endian. Only complete packets
	// are sent so the receiving AVAudioEngine can validate before playback.
	packetBytes = sampleRate / 50 * 4
)

var le = binary.LittleEndian

type pair struct{ left, right float64 }
type audioFormat struct {
	rate, channels, width int
	floating              bool
	gain                  [8]pair
}

// parseMix reads WAVEFORMATEX with optional WAVEFORMATEXTENSIBLE fields.
// PCM samples narrower than the container are left aligned in Windows.
func parseMix(p []byte) (audioFormat, error) {
	var f audioFormat
	if len(p) < 18 {
		return f, errFormat
	}
	tag := le.Uint16(p)
	f.channels = int(le.Uint16(p[2:]))
	f.rate = int(le.Uint32(p[4:]))
	depth := int(le.Uint16(p[14:]))
	if f.rate < 8000 || f.rate > 384000 || f.channels < 1 || f.channels > 8 || (depth != 16 && depth != 24 && depth != 32) {
		return f, errFormat
	}
	f.width = depth / 8
	if int(le.Uint16(p[12:])) != f.channels*f.width {
		return f, errFormat
	}
	var mask uint32
	if tag == 0xfffe {
		if len(p) < 40 || le.Uint16(p[16:]) < 22 || int(le.Uint16(p[18:])) > depth {
			return f, errFormat
		}
		mask = le.Uint32(p[20:])
		if mask != 0 && bits.OnesCount32(mask) != f.channels {
			return f, errFormat
		}
		// KSDATAFORMAT_SUBTYPE_PCM / _IEEE_FLOAT, in little-endian GUID order.
		if !bytes.Equal(p[26:40], []byte{0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113}) {
			return f, errFormat
		}
		tag = le.Uint16(p[24:])
	}
	f.floating = tag == 3
	if tag != 1 && (!f.floating || depth != 32) {
		return f, errFormat
	}
	if f.channels == 1 {
		f.gain[0] = pair{1, 1}
		return f, nil
	}
	if mask == 0 {
		// Standard front pair followed by center, LFE and surrounds.
		mask = (1 << f.channels) - 1
		if f.channels == 4 {
			mask = 0x33
		}
		if f.channels == 5 {
			mask = 0x37
		}
		if f.channels == 7 {
			mask = 0x70f
		}
		if f.channels == 8 {
			mask = 0x63f
		}
	}
	var sum pair
	for i := 0; i < f.channels; i++ {
		pos := bits.TrailingZeros32(mask)
		mask &= mask - 1
		switch pos {
		case 0:
			f.gain[i] = pair{1, 0}
		case 1:
			f.gain[i] = pair{0, 1}
		case 2:
			f.gain[i] = pair{.707, .707}
		case 3: // don't mix the subwoofer into stereo
		case 4, 6, 9, 12, 15:
			f.gain[i] = pair{.5, 0}
		case 5, 7, 10, 14, 17:
			f.gain[i] = pair{0, .5}
		default:
			f.gain[i] = pair{.5, .5}
		}
		sum.left += f.gain[i].left
		sum.right += f.gain[i].right
	}
	// Bound the mix even if every channel is at full scale.
	for i := 0; i < f.channels; i++ {
		f.gain[i].left /= max(1.0, sum.left)
		f.gain[i].right /= max(1.0, sum.right)
	}
	return f, nil
}

func (f audioFormat) stereo(p []byte) pair {
	var out pair
	for i := 0; i < f.channels; i++ {
		var sample float64
		switch {
		case f.floating:
			sample = float64(math.Float32frombits(le.Uint32(p)))
			if math.IsNaN(sample) || math.IsInf(sample, 0) {
				sample = 0
			}
		case f.width == 2:
			sample = float64(int16(le.Uint16(p))) / 32768
		case f.width == 3:
			sample = float64(int32(p[0])<<8|int32(p[1])<<16|int32(p[2])<<24) / 2147483648
		case f.width == 4:
			sample = float64(int32(le.Uint32(p))) / 2147483648
		}
		out.left += sample * f.gain[i].left
		out.right += sample * f.gain[i].right
		p = p[f.width:]
	}
	return out
}

func pcm(x float64) uint16 {
	return uint16(int16(math.Round(min(32767.0, max(-32768.0, x*32768)))))
}

type converter struct {
	format  audioFormat
	last    pair
	started bool
	phase   int
	data    []byte
}

// consume preserves fractional phase across WASAPI packets. A nil packet is
// AUDCLNT_BUFFERFLAGS_SILENT. Callback ownership transfers as a whole packet.
func (c *converter) consume(ctx context.Context, p []byte, frames int, emit func([]byte) bool) bool {
	f := c.format
	frameBytes := f.channels * f.width
	if frames < 0 || frames > f.rate || (p != nil && len(p) != frameBytes*frames) {
		return false
	}
	for i := 0; i < frames; i++ {
		if i%128 == 0 && ctx.Err() != nil {
			return false
		}
		var current pair
		if p != nil {
			current = f.stereo(p[i*frameBytes:])
		}
		if !c.started {
			c.started = true
			c.last = current
		}
		for c.phase < sampleRate {
			// A matching rate takes an exact, zero-latency path. Otherwise keep a
			// one-frame interpolation history without looking ahead in the stream.
			v := current
			if f.rate != sampleRate {
				t := float64(c.phase) / sampleRate
				v.left = c.last.left + (current.left-c.last.left)*t
				v.right = c.last.right + (current.right-c.last.right)*t
			}
			if c.data == nil {
				c.data = make([]byte, 0, packetBytes)
			}
			c.data = le.AppendUint16(c.data, pcm(v.left))
			c.data = le.AppendUint16(c.data, pcm(v.right))
			c.phase += f.rate
			if len(c.data) == packetBytes {
				if ctx.Err() != nil || !emit(c.data) {
					return false
				}
				c.data = nil
			}
		}
		c.phase -= sampleRate
		c.last = current
	}
	return true
}

// Timed loopback capture can stop returning packets entirely during silence.
// Drain the final partial packet once and never carry it to the next clip.
func (c *converter) flush(ctx context.Context, emit func([]byte) bool) bool {
	p := c.data
	*c = converter{format: c.format}
	return len(p) == 0 || (ctx.Err() == nil && emit(p[:packetBytes]))
}
