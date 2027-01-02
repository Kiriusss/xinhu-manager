package winmedia

import (
	"bytes"
	"context"
	"image"
	_ "image/jpeg"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

// Local-only presentation data. No network requests, file lookups or history.
type Track struct {
	Title, Artist   string
	Playing, Paused bool
	Cover           image.Image
	Timeline        Timeline
}

// Zero duration means the player has not published a usable timeline.
// All values come from the same Windows media session as the cover.
type Timeline struct {
	Position, Duration time.Duration
	Updated            time.Time
	Rate               float64
}

func (t Timeline) Elapsed(now time.Time) time.Duration {
	if t.Duration <= 0 {
		return 0
	}
	base := max(0, min(t.Position, t.Duration))
	if t.Rate > 0 && !t.Updated.IsZero() && now.After(t.Updated) {
		delta := float64(now.Sub(t.Updated)) * t.Rate
		if delta >= float64(t.Duration-base) {
			return t.Duration
		}
		base += time.Duration(delta)
	}
	return base
}

func mediaTimeline(session *com, rate float64) Timeline {
	info := mediaObject(session, 8) // GetTimelineProperties
	if info == nil {
		return Timeline{}
	}
	defer info.release()
	var start, end, position, stamp int64
	for _, v := range []struct {
		slot  int
		value *int64
	}{{6, &start}, {7, &end}, {10, &position}} {
		hr, _, _ := syscall.SyscallN(info.method(v.slot), info.self(), uintptr(unsafe.Pointer(v.value)))
		if int32(hr) < 0 {
			return Timeline{}
		}
	}
	// TimeSpan uses 100 ns units. Ignore missing and unbounded durations.
	if start < 0 || end <= start || end-start > (1<<63-1)/100 || position < start {
		return Timeline{}
	}
	t := Timeline{
		Position: time.Duration(min(position, end)-start) * 100,
		Duration: time.Duration(end-start) * 100,
		Rate:     rate,
	}
	hr, _, _ := syscall.SyscallN(info.method(11), info.self(), uintptr(unsafe.Pointer(&stamp)))
	const unixEpochTicks = 116444736000000000
	if int32(hr) >= 0 && stamp >= unixEpochTicks && stamp-unixEpochTicks <= (1<<63-1)/100 {
		t.Updated = time.Unix(0, (stamp-unixEpochTicks)*100)
	}
	return t
}

func mediaObject(v *com, slot int) *com {
	var obj *com
	hr, _, _ := syscall.SyscallN(v.method(slot), v.self(), uintptr(unsafe.Pointer(&obj)))
	if int32(hr) < 0 {
		return nil
	}
	return obj
}

func mediaText(props *com, slot int) string {
	var name uintptr
	hr, _, _ := syscall.SyscallN(props.method(slot), props.self(), uintptr(unsafe.Pointer(&name)))
	if int32(hr) < 0 || name == 0 {
		return ""
	}
	defer hstringDelete.Call(name)
	var length uint32
	ptr, _, _ := hstringBuffer.Call(name, uintptr(unsafe.Pointer(&length)))
	if ptr == 0 || length == 0 {
		return ""
	}
	var buf [512]uint16
	n := min(len(buf), int(length))
	kernel.NewProc("RtlMoveMemory").Call(uintptr(unsafe.Pointer(&buf[0])), ptr, uintptr(2*n))
	return strings.Join(strings.Fields(syscall.UTF16ToString(buf[:n])), " ")
}

func selectedPlayer(ctx context.Context, cloud bool) *com {
	if cloud {
		return cloudMusicSession(ctx)
	}
	manager := mediaManager(ctx)
	if manager == nil {
		return nil
	}
	defer manager.release()
	return mediaObject(manager, 6) // GetCurrentSession
}

// Read after dispatch so the card describes the new player state, including
// a paused NetEase session, without requesting another transport command.
func NowPlaying(ctx context.Context, cloud bool) (track Track) {
	return ReadTrack(ctx, cloud, Track{})
}

// ReadTrack can reuse the artwork already on the card during hover.
func ReadTrack(ctx context.Context, cloud bool, previous Track) (track Track) {
	if ctx.Err() != nil || roInit.Find() != nil {
		return
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	hr, _, _ := roInit.Call(1)
	if int32(hr) < 0 {
		return
	}
	defer roUninit.Call()
	session := selectedPlayer(ctx, cloud)
	if session == nil {
		return
	}
	defer session.release()
	var rate float64
	if info := mediaObject(session, 9); info != nil { // GetPlaybackInfo
		var state int32
		hr, _, _ = syscall.SyscallN(info.method(7), info.self(), uintptr(unsafe.Pointer(&state)))
		if int32(hr) >= 0 {
			track.Playing, track.Paused = state == 4, state == 5
		}
		if track.Playing {
			rate = 1
			if ref := mediaObject(info, 10); ref != nil { // PlaybackRate, IReference<double>
				var value float64
				hr, _, _ = syscall.SyscallN(ref.method(6), ref.self(), uintptr(unsafe.Pointer(&value)))
				ref.release()
				if int32(hr) >= 0 && value > 0 && value <= 16 {
					rate = value
				}
			}
		}
		info.release()
	}
	track.Timeline = mediaTimeline(session, rate)
	op := mediaObject(session, 7) // TryGetMediaPropertiesAsync
	var props *com
	if op == nil || !mediaResult(ctx, op, unsafe.Pointer(&props)) || props == nil {
		return
	}
	defer props.release()
	track.Title, track.Artist = mediaText(props, 6), mediaText(props, 9)
	if track.Artist == "" {
		track.Artist = mediaText(props, 8) // AlbumArtist
	}
	if previous.Cover != nil && previous.Title == track.Title && previous.Artist == track.Artist {
		track.Cover = previous.Cover
	} else if track.Title != "" && ctx.Err() == nil {
		if thumb := mediaObject(props, 15); thumb != nil {
			defer thumb.release()
			track.Cover = mediaCover(ctx, thumb)
		}
	}
	return
}

var (
	iidRandomStream = syscall.GUID{Data1: 0x905a0fe1, Data2: 0xbc53, Data3: 0x11df, Data4: [8]byte{0x8c, 0x49, 0, 0x1e, 0x4f, 0xc6, 0x86, 0xda}}
	iidMediaBuffer  = syscall.GUID{Data1: 0x71af914d, Data2: 0xc10f, Data3: 0x484b, Data4: [8]byte{0xbc, 0x50, 0x14, 0xbc, 0x62, 0x3b, 0x3a, 0x27}}
	iidByteAccess   = syscall.GUID{Data1: 0x905a0fef, Data2: 0xbc53, Data3: 0x11df, Data4: [8]byte{0x8c, 0x49, 0, 0x1e, 0x4f, 0xc6, 0x86, 0xda}}
)

func mediaQuery(v *com, iid *syscall.GUID) *com {
	var obj *com
	hr, _, _ := syscall.SyscallN(v.method(0), v.self(), uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(&obj)))
	if int32(hr) < 0 {
		return nil
	}
	return obj
}

// Consume only the in-memory thumbnail supplied by the OS. Refuse large
// artwork before allocation; the indicator has a built-in fallback.
func mediaCover(ctx context.Context, ref *com) image.Image {
	op := mediaObject(ref, 6) // IRandomAccessStreamReference.OpenReadAsync
	var opened *com
	if op == nil || !mediaResult(ctx, op, unsafe.Pointer(&opened)) || opened == nil {
		return nil
	}
	defer opened.release()
	stream := mediaQuery(opened, &iidRandomStream)
	if stream == nil {
		return nil
	}
	defer stream.release()
	var size uint64
	hr, _, _ := syscall.SyscallN(stream.method(6), stream.self(), uintptr(unsafe.Pointer(&size)))
	if int32(hr) < 0 || size == 0 || size > 2<<20 || ctx.Err() != nil {
		return nil
	}
	var input, buf, read, result *com
	hr, _, _ = syscall.SyscallN(stream.method(8), stream.self(), 0, uintptr(unsafe.Pointer(&input))) // GetInputStreamAt(0)
	if int32(hr) < 0 || input == nil {
		return nil
	}
	defer input.release()
	factory := mediaFactory("Windows.Storage.Streams.Buffer", &iidMediaBuffer)
	if factory == nil {
		return nil
	}
	defer factory.release()
	hr, _, _ = syscall.SyscallN(factory.method(6), factory.self(), uintptr(size), uintptr(unsafe.Pointer(&buf)))
	if int32(hr) < 0 || buf == nil {
		return nil
	}
	defer buf.release()
	hr, _, _ = syscall.SyscallN(input.method(6), input.self(), buf.self(), uintptr(size), 0, uintptr(unsafe.Pointer(&read))) // ReadAsync
	// IAsyncOperationWithProgress has two additional progress accessors
	// before Completed and GetResults, unlike the other operations here.
	if int32(hr) < 0 || read == nil || !awaitMedia(ctx, read, 10, unsafe.Pointer(&result)) || result == nil {
		return nil
	}
	defer result.release()
	var n uint32
	hr, _, _ = syscall.SyscallN(result.method(7), result.self(), uintptr(unsafe.Pointer(&n)))
	if int32(hr) < 0 || uint64(n) != size || ctx.Err() != nil {
		return nil
	}
	access := mediaQuery(result, &iidByteAccess)
	if access == nil {
		return nil
	}
	defer access.release()
	var data *byte
	hr, _, _ = syscall.SyscallN(access.method(3), access.self(), uintptr(unsafe.Pointer(&data)))
	if int32(hr) < 0 || data == nil {
		return nil
	}
	return decodeCover(unsafe.Slice(data, n))
}

func decodeCover(data []byte) image.Image {
	cfg, kind, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || (kind != "png" && kind != "jpeg") || cfg.Width < 1 || cfg.Height < 1 ||
		cfg.Width > 2048 || cfg.Height > 2048 || cfg.Width*cfg.Height > 2<<20 {
		return nil
	}
	im, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil
	}
	return im
}
