package winclip

import (
	"context"
	"errors"
	"image"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

const (
	cfDIB         = 8
	cfUnicodeText = 13
	cfHDrop       = 15
	cfDIBV5       = 17
)

var (
	errWrite = errors.New("could not write clipboard")

	user32       = syscall.NewLazyDLL("user32.dll")
	kernel32     = syscall.NewLazyDLL("kernel32.dll")
	getSequence  = user32.NewProc("GetClipboardSequenceNumber")
	openBoard    = user32.NewProc("OpenClipboard")
	openWindow   = user32.NewProc("GetOpenClipboardWindow")
	closeBoard   = user32.NewProc("CloseClipboard")
	emptyBoard   = user32.NewProc("EmptyClipboard")
	getData      = user32.NewProc("GetClipboardData")
	setData      = user32.NewProc("SetClipboardData")
	isAvailable  = user32.NewProc("IsClipboardFormatAvailable")
	register     = user32.NewProc("RegisterClipboardFormatW")
	owner        = user32.NewProc("GetClipboardOwner")
	windowPID    = user32.NewProc("GetWindowThreadProcessId")
	processName  = kernel32.NewProc("QueryFullProcessImageNameW")
	globalAlloc  = kernel32.NewProc("GlobalAlloc")
	globalSize   = kernel32.NewProc("GlobalSize")
	globalLock   = kernel32.NewProc("GlobalLock")
	globalUnlock = kernel32.NewProc("GlobalUnlock")
	globalFree   = kernel32.NewProc("GlobalFree")
	moveMemory   = kernel32.NewProc("RtlMoveMemory")

	driveType    = kernel32.NewProc("GetDriveTypeW")
	dropEffect   = format("Preferred DropEffect")
	pngFormat    = format("PNG")
	imageFormats = []imageFormat{
		{id: pngFormat}, {id: format("image/png")},
		{id: cfDIBV5, dib: true}, {id: cfDIB, dib: true},
	}
	remote  = format("local.kirius.xinhu-manager.remote-clip")
	exclude = format("ExcludeClipboardContentFromMonitorProcessing")
	flags   = []uintptr{format("CanIncludeInClipboardHistory"), format("CanUploadToCloudClipboard")}
	blocked = []uintptr{
		remote, exclude,
		format("Clipboard Viewer Ignore"), format("Clipboard Monitor Ignore"),
		format("KeePassCF"), format("KeePassX"), format("KeePassXC"),
		format("1Password"), format("Bitwarden"), format("org.nspasteboard.ConcealedType"),
	}
	fileFallback = []uintptr{
		format("FileGroupDescriptor"), format("FileGroupDescriptorW"), format("FileContents"),
		format("FileName"), format("FileNameW"), format("Shell IDList Array"),
	}
)

func format(name string) uintptr {
	w, _ := syscall.UTF16PtrFromString(name)
	id, _, _ := register.Call(uintptr(unsafe.Pointer(w)))
	return id
}

func Sequence() uint32 {
	n, _, _ := getSequence.Call()
	return uint32(n)
}

// Owns reports whether hwnd still owns the clipboard after a successful
// write. Sample the sequence first, then check ownership to avoid treating
// an intervening local copy as our own.
func Owns(hwnd uintptr) bool {
	h, _, _ := owner.Call()
	return hwnd != 0 && h == hwnd
}

func available(id uintptr) bool {
	ok, _, _ := isAvailable.Call(id)
	return ok != 0
}

// Some password managers mark the copy private, others only identify the
// owner application. Neither mechanism recognizes arbitrary unmarked secrets.
func passwordOwner() bool {
	hwnd, _, _ := owner.Call()
	if hwnd == 0 {
		return false
	}
	var pid uint32
	windowPID.Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	if pid == 0 {
		return false
	}
	h, err := syscall.OpenProcess(0x1000, false, pid) // PROCESS_QUERY_LIMITED_INFORMATION
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(h)
	var path [1024]uint16
	n := uint32(len(path))
	ok, _, _ := processName.Call(uintptr(h), 0, uintptr(unsafe.Pointer(&path[0])), uintptr(unsafe.Pointer(&n)))
	if ok == 0 || n > uint32(len(path)) {
		return false
	}
	name := strings.ToLower(filepath.Base(syscall.UTF16ToString(path[:n])))
	for _, m := range []string{"1password", "bitwarden", "keepass", "dashlane", "lastpass", "enpass", "protonpass", "proton pass"} {
		if strings.HasPrefix(name, m) {
			return true
		}
	}
	return false
}

// GlobalLock pointers stay valid only until the matching unlock. Copy from
// HGLOBAL under the clipboard lock; never hand that memory to the codec.
func snapshot(id uintptr, limit int) []byte {
	b, _ := snapshotData(id, limit)
	return b
}

func snapshotData(id uintptr, limit int) ([]byte, error) {
	h, _, _ := getData.Call(id)
	if h == 0 {
		return nil, ErrBusy
	}
	n, _, _ := globalSize.Call(h)
	if n == 0 || n > uintptr(limit) {
		return nil, errInvalid
	}
	p, _, _ := globalLock.Call(h)
	if p == 0 {
		return nil, ErrBusy
	}
	defer globalUnlock.Call(h)
	b := make([]byte, n)
	moveMemory.Call(uintptr(unsafe.Pointer(&b[0])), p, n)
	return b, nil
}

// Only reopen for fallback formats, and only for the original sequence.
// Never hold OpenClipboard while decoding or re-encoding an image.
func fallbackImage(f imageFormat, expected uint32) ([]byte, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if ok, _, _ := openBoard.Call(0); ok == 0 {
		return nil, ErrBusy
	}
	defer closeBoard.Call()
	if Sequence() != expected {
		return nil, ErrChanged
	}
	return snapshotData(f.id, f.limit())
}

func localFile(path string) bool {
	// Called after drivePath, and only after releasing the clipboard lock.
	// A mapped network drive can look like an ordinary DOS drive letter.
	if !filepath.IsLocal(path[3:]) {
		return false
	}
	root := [4]uint16{uint16(path[0]), ':', '\\', 0}
	typ, _, _ := driveType.Call(uintptr(unsafe.Pointer(&root[0])))
	return typ == 2 || typ == 3 || typ == 5 || typ == 6
}

type boardItem struct {
	id     uintptr
	data   []byte
	images []imageFormat
}

func readBoard(text, images, files bool) (boardItem, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if ok, _, _ := openBoard.Call(0); ok == 0 {
		return boardItem{}, ErrBusy
	}
	defer closeBoard.Call()
	for _, id := range blocked {
		if id == 0 || available(id) {
			return boardItem{}, nil
		}
	}
	for _, id := range flags {
		if id == 0 {
			return boardItem{}, nil
		}
		if available(id) {
			b := snapshot(id, 64)
			if len(b) < 4 || le.Uint32(b) != 1 {
				return boardItem{}, nil
			}
		}
	}
	if passwordOwner() {
		return boardItem{}, nil
	}
	// Explorer advertises FileNameW, a shell ID list or other fallbacks in
	// addition to CF_HDROP. Native file drops take precedence over those.
	if available(cfHDrop) {
		if !files || dropEffect == 0 || (available(dropEffect) && !copyEffect(snapshot(dropEffect, 64))) {
			return boardItem{}, nil
		}
		return boardItem{id: cfHDrop, data: snapshot(cfHDrop, maxPathBytes)}, nil
	}
	// Virtual shell objects cannot be resolved to ordinary local files.
	// Never downgrade them to the displayed path, image or alternate text.
	for _, id := range fileFallback {
		if id == 0 || available(id) {
			return boardItem{}, nil
		}
	}
	var formats []imageFormat
	for _, f := range imageFormats {
		if f.id != 0 && available(f.id) {
			if !images {
				return boardItem{}, nil
			}
			formats = append(formats, f)
		}
	}
	if len(formats) > 0 {
		first := formats[0]
		b, err := snapshotData(first.id, first.limit())
		return boardItem{images: formats, data: b}, err
	}
	if text && available(cfUnicodeText) {
		return boardItem{id: cfUnicodeText, data: snapshot(cfUnicodeText, maxUTF16)}, nil
	}
	return boardItem{}, nil
}

// Read ignores unsupported, private, stale and self-originated content.
func Read() (kind string, data []byte, err error) {
	return ReadEnabled(true, true, true)
}

// ReadEnabled skips disabled content before reading its payload, including
// text fallbacks attached to otherwise-disabled images.
func ReadEnabled(text, images, files bool) (kind string, data []byte, err error) {
	if !text && !images && !files {
		return "", nil, nil
	}
	before := Sequence()
	item, err := readBoard(text, images, files)
	if before != Sequence() {
		return "", nil, ErrChanged
	}
	if len(item.images) > 0 {
		data, imageErr := readImage(item.images, func(f imageFormat) ([]byte, error) {
			if f == item.images[0] {
				first := item.data
				item.data = nil // Let a failed snapshot go before loading a large fallback.
				return first, err
			}
			return fallbackImage(f, before)
		}, func() bool { return before == Sequence() })
		return "png", data, imageErr
	}
	if err != nil || len(item.data) == 0 {
		return "", nil, err
	}
	switch item.id {
	case cfHDrop:
		kind, data = "files", dropPaths(item.data, localFile)
	case cfUnicodeText:
		kind, data = "text", wireText(item.data)
	}
	if len(data) == 0 || before != Sequence() {
		return "", nil, nil
	}
	return kind, data, nil
}

func allocate(b []byte) uintptr {
	return allocateBlock(len(b), func(p uintptr) {
		moveMemory.Call(p, uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)))
	})
}

func allocateDIB(im image.Image) uintptr {
	return allocateBlock(dibSize(im), func(p uintptr) {
		writeDIB(im, func(offset int, block []byte) {
			moveMemory.Call(p+uintptr(offset), uintptr(unsafe.Pointer(&block[0])), uintptr(len(block)))
		})
	})
}

func allocateBlock(size int, fill func(uintptr)) uintptr {
	if size <= 0 {
		return 0
	}
	h, _, _ := globalAlloc.Call(0x42, uintptr(size)) // GMEM_MOVEABLE | GMEM_ZEROINIT
	if h == 0 {
		return 0
	}
	p, _, _ := globalLock.Call(h)
	if p == 0 {
		globalFree.Call(h)
		return 0
	}
	fill(p)
	globalUnlock.Call(h)
	return h
}

type entry struct {
	format uintptr
	data   []byte
	handle uintptr
}

func Write(hwnd uintptr, kind string, data []byte) error {
	return WriteIfUnchanged(hwnd, kind, data, Sequence())
}

// WriteIfUnchanged allows a caller that queues work to keep the sequence from
// receipt, including across retries. Never empty an intervening local copy.
func WriteIfUnchanged(hwnd uintptr, kind string, data []byte, expected uint32) error {
	return WriteIfActive(context.Background(), hwnd, kind, data, expected)
}

// WriteIfActive also drops in-flight conversions on pause or disconnect.
func WriteIfActive(ctx context.Context, hwnd uintptr, kind string, data []byte, expected uint32) error {
	if hwnd == 0 {
		return errWrite
	}
	if Sequence() != expected {
		return ErrChanged
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	items := []entry{{format: remote, data: []byte{1}}, {format: exclude, data: []byte{1, 0, 0, 0}}}
	var dib image.Image
	switch kind {
	case "files":
		b, err := windowsDrop(data, localFile)
		if err != nil {
			return err
		}
		items = append(items, entry{format: cfHDrop, data: b}, entry{format: dropEffect, data: []byte{1, 0, 0, 0}})
	case "text":
		b, err := windowsText(data)
		if err != nil {
			return err
		}
		items = append(items, entry{format: cfUnicodeText, data: b})
	case "png":
		// Avoid repeating a large conversion on every retry when another
		// window is holding the clipboard. OpenClipboard below is definitive.
		if h, _, _ := openWindow.Call(); h != 0 {
			return ErrBusy
		}
		dib = decodePNG(data)
		if dib == nil {
			return errInvalid
		}
		items = append(items, entry{format: pngFormat, data: data}, entry{format: cfDIB})
	default:
		return errInvalid
	}
	if Sequence() != expected {
		return ErrChanged
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	// Allocate all handles before clearing any existing clipboard content.
	defer func() {
		for _, v := range items {
			if v.handle != 0 {
				globalFree.Call(v.handle)
			}
		}
	}()
	for i, v := range items {
		if v.format == 0 {
			return errWrite
		}
		if v.format == cfDIB {
			items[i].handle = allocateDIB(dib)
		} else {
			items[i].handle = allocate(v.data)
		}
		if items[i].handle == 0 {
			return errWrite
		}
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if ok, _, _ := openBoard.Call(hwnd); ok == 0 {
		return ErrBusy
	}
	defer closeBoard.Call()
	if Sequence() != expected {
		return ErrChanged
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if ok, _, _ := emptyBoard.Call(); ok == 0 {
		return errWrite
	}
	for i, v := range items {
		if ok, _, _ := setData.Call(v.format, v.handle); ok == 0 {
			return errWrite
		}
		items[i].handle = 0 // Transferred to the OS.
	}
	return nil
}
