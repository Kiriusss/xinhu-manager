package winmedia

import (
	"context"
	"fmt"
	"runtime"
	"syscall"
	"time"
	"unsafe"
)

// WASAPI production calls are confined to one thread. No capture device
// enumeration, microphone fallback or recording to disk is permitted.
var (
	ole             = systemDLL("ole32.dll")
	clsidEnumerator = syscall.GUID{Data1: 0xbcde0395, Data2: 0xe52f, Data3: 0x467c, Data4: [8]byte{0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e}}
	iidEnumerator   = syscall.GUID{Data1: 0xa95664d2, Data2: 0x9614, Data3: 0x4f35, Data4: [8]byte{0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6}}
	iidAudioClient  = syscall.GUID{Data1: 0x1cb9ad4c, Data2: 0xdbfa, Data3: 0x4c32, Data4: [8]byte{0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2}}
	iidCapture      = syscall.GUID{Data1: 0xc8adbd64, Data2: 0xe71e, Data3: 0x48a0, Data4: [8]byte{0xa4, 0xde, 0x18, 0x5c, 0x39, 0x5c, 0xd3, 0x17}}
)

type com struct{ table *uintptr }

func (v *com) method(n int) uintptr { return unsafe.Slice(v.table, n+1)[n] }
func (v *com) self() uintptr        { return uintptr(unsafe.Pointer(v)) }
func (v *com) release()             { syscall.SyscallN(v.method(2), v.self()) }

// Audio streams the current default multimedia render endpoint in shared
// loopback mode. The subscriber must request a new stream on device loss.
func Audio(ctx context.Context, emit func([]byte) bool) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !interactiveDesktop() || emit == nil {
		return errSound
	}
	return withOutput(func(client *com, mix *byte, format audioFormat) error {
		return stream(ctx, emit, client, mix, format)
	})
}

// Keep the default playback endpoint and its interfaces on one apartment.
func withRenderEndpoint(use func(*com) error) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 2) // COINIT_APARTMENTTHREADED
	if int32(hr) < 0 {
		return fmt.Errorf("%w（COM 0x%08X）", errSound, uint32(hr))
	}
	defer ole.NewProc("CoUninitialize").Call()
	var enum, endpoint *com
	hr, _, _ = ole.NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&clsidEnumerator)), 0, 1, uintptr(unsafe.Pointer(&iidEnumerator)), uintptr(unsafe.Pointer(&enum)))
	if int32(hr) < 0 || enum == nil {
		return fmt.Errorf("%w（设备枚举 0x%08X）", errSound, uint32(hr))
	}
	defer enum.release()
	// IMMDeviceEnumerator::GetDefaultAudioEndpoint(eRender, eMultimedia)
	hr, _, _ = syscall.SyscallN(enum.method(4), enum.self(), 0, 1, uintptr(unsafe.Pointer(&endpoint)))
	if int32(hr) < 0 || endpoint == nil {
		return fmt.Errorf("%w（默认输出 0x%08X）", errSound, uint32(hr))
	}
	defer endpoint.release()
	return use(endpoint)
}

// OutputVolume only queries the endpoint. No audio stream is created.
func OutputVolume() (percent int, muted, ok bool) {
	iid := syscall.GUID{Data1: 0x5cdf2c82, Data2: 0x841e, Data3: 0x4546, Data4: [8]byte{0x97, 0x22, 0x0c, 0xf7, 0x40, 0x78, 0x22, 0x9a}}
	err := withRenderEndpoint(func(endpoint *com) error {
		var volume *com
		hr, _, _ := syscall.SyscallN(endpoint.method(3), endpoint.self(), uintptr(unsafe.Pointer(&iid)), 23, 0, uintptr(unsafe.Pointer(&volume)))
		if int32(hr) < 0 || volume == nil {
			return errSound
		}
		defer volume.release()
		var scalar float32
		var mute int32
		hr, _, _ = syscall.SyscallN(volume.method(9), volume.self(), uintptr(unsafe.Pointer(&scalar))) // GetMasterVolumeLevelScalar
		if int32(hr) < 0 || !(scalar >= 0 && scalar <= 1) {
			return errSound
		}
		hr, _, _ = syscall.SyscallN(volume.method(15), volume.self(), uintptr(unsafe.Pointer(&mute))) // GetMute
		if int32(hr) < 0 {
			return errSound
		}
		percent, muted = int(scalar*100+0.5), mute != 0
		return nil
	})
	return percent, muted, err == nil
}

// The callback runs before the mix format and client are released.
func withOutput(use func(*com, *byte, audioFormat) error) error {
	return withRenderEndpoint(func(endpoint *com) error {
		var client *com
		// IMMDevice::Activate(IAudioClient, CLSCTX_ALL)
		hr, _, _ := syscall.SyscallN(endpoint.method(3), endpoint.self(), uintptr(unsafe.Pointer(&iidAudioClient)), 23, 0, uintptr(unsafe.Pointer(&client)))
		if int32(hr) < 0 || client == nil {
			return fmt.Errorf("%w（音频客户端 0x%08X）", errSound, uint32(hr))
		}
		defer client.release()
		var mix *byte
		hr, _, _ = syscall.SyscallN(client.method(8), client.self(), uintptr(unsafe.Pointer(&mix)))
		if int32(hr) < 0 || mix == nil {
			return fmt.Errorf("%w（混音格式 0x%08X）", errSound, uint32(hr))
		}
		defer ole.NewProc("CoTaskMemFree").Call(uintptr(unsafe.Pointer(mix)))
		raw := unsafe.Slice(mix, 18)
		if le.Uint16(raw) == 0xfffe && le.Uint16(raw[16:]) >= 22 {
			raw = unsafe.Slice(mix, 40)
		}
		format, err := parseMix(raw)
		if err != nil {
			return err
		}
		return use(client, mix, format)
	})
}

func stream(ctx context.Context, emit func([]byte) bool, client *com, mix *byte, format audioFormat) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !interactiveDesktop() {
		return errSound
	}
	var reader *com
	// IAudioClient::Initialize(SHARED, LOOPBACK, 100ms, 0, native mix, nil)
	hr, _, _ := syscall.SyscallN(client.method(3), client.self(), 0, 0x20000, 1_000_000, 0, uintptr(unsafe.Pointer(mix)), 0)
	if int32(hr) < 0 {
		return errSound
	}
	var capacity uint32
	hr, _, _ = syscall.SyscallN(client.method(4), client.self(), uintptr(unsafe.Pointer(&capacity)))
	if int32(hr) < 0 || capacity == 0 || int(capacity) > format.rate {
		return errSound
	}
	hr, _, _ = syscall.SyscallN(client.method(14), client.self(), uintptr(unsafe.Pointer(&iidCapture)), uintptr(unsafe.Pointer(&reader)))
	if int32(hr) < 0 || reader == nil {
		return errSound
	}
	defer reader.release()
	if err := ctx.Err(); err != nil {
		return err
	}
	hr, _, _ = syscall.SyscallN(client.method(10), client.self()) // Start
	if int32(hr) < 0 {
		return errSound
	}
	defer syscall.SyscallN(client.method(11), client.self()) // Stop before releasing reader and client
	c := converter{format: format}
	scratch := make([]byte, int(capacity)*format.width*format.channels)
	ticker := time.NewTicker(8 * time.Millisecond)
	defer ticker.Stop()
	last, desktopCheck := time.Now(), time.Now()
	lastHeartbeat := last
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case now := <-ticker.C:
			if now.Sub(desktopCheck) >= 300*time.Millisecond {
				if !interactiveDesktop() {
					return errSound
				}
				desktopCheck = now
			}
			for ctx.Err() == nil {
				data, n, flags, err := reader.packet(scratch, capacity, format.width*format.channels)
				if err != nil {
					return err
				}
				if n == 0 {
					if len(c.data) != 0 && time.Since(last) > 40*time.Millisecond && !c.flush(ctx, emit) {
						return ctx.Err()
					}
					// A silent render endpoint may stop producing packets. Keep
					// the subscription alive without streaming continuous zeros.
					if now.Sub(last) >= time.Second && now.Sub(lastHeartbeat) >= time.Second {
						if ctx.Err() != nil || !emit(make([]byte, packetBytes)) {
							return ctx.Err()
						}
						lastHeartbeat = now
					}
					break
				}
				if flags&1 != 0 || time.Since(last) > 120*time.Millisecond {
					c = converter{format: format}
				}
				last = time.Now()
				if !c.consume(ctx, data, n, emit) {
					return ctx.Err()
				}
			}
		}
	}
}

// IAudioCaptureClient::GetBuffer returns a borrowed buffer. Release it on
// this thread before resampling or sending anything to the network.
func (r *com) packet(scratch []byte, capacity uint32, align int) ([]byte, int, uint32, error) {
	var n, flags uint32
	var data *byte
	hr, _, _ := syscall.SyscallN(r.method(3), r.self(), uintptr(unsafe.Pointer(&data)), uintptr(unsafe.Pointer(&n)), uintptr(unsafe.Pointer(&flags)), 0, 0)
	if int32(hr) < 0 {
		return nil, 0, 0, errSound
	}
	if n == 0 {
		return nil, 0, 0, nil
	} // AUDCLNT_S_BUFFER_EMPTY, nothing to release
	var buf []byte
	bad := n > capacity
	if !bad && flags&2 == 0 { // AUDCLNT_BUFFERFLAGS_SILENT permits a null data pointer
		if data == nil {
			bad = true
		} else {
			buf = scratch[:int(n)*align]
			copy(buf, unsafe.Slice(data, len(buf)))
		}
	}
	hr, _, _ = syscall.SyscallN(r.method(4), r.self(), uintptr(n))
	if bad || int32(hr) < 0 {
		return nil, 0, 0, errSound
	}
	return buf, int(n), flags, nil
}
