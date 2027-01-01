package winmedia

import (
	"errors"
	"math"
)

var (
	errPrivilege  = errors.New("请从普通用户桌面启动心狐互联")
	errDesktop    = errors.New("请在解锁后的普通 Windows 桌面使用跨屏")
	errHeld       = errors.New("请先松开 Windows 的鼠标按钮和修饰键")
	errInput      = errors.New("无法继续控制 Windows，已释放共享键鼠")
	errForeground = errors.New("请在同一用户的普通 Windows 桌面使用共享键鼠")
	errTakeover   = errors.New("检测到本机鼠标活动，已收回控制")
)

// Native Windows INPUT is 40 bytes on both supported architectures. The
// 32-byte union starts at offset 8. No remotely supplied flags or scan codes.
type inputEvent struct {
	kind  uint32
	_     uint32
	words [8]uint32
}

const inputTag = 0x5848494e

func mouseEvent(flags uint32, data int) inputEvent {
	return inputEvent{words: [8]uint32{2: uint32(data), 3: flags, 6: inputTag}}
}
func mouseButton(number int, down bool) inputEvent {
	flags := [5]uint32{0x02, 0x08, 0x20, 0x80, 0x80}[number]
	if !down {
		flags <<= 1
	}
	return mouseEvent(flags, max(number-2, 0))
}

func keyEvent(vk int, down bool) inputEvent {
	var flags uint32
	if vk >= 0x21 && vk <= 0x28 || vk == 0x2d || vk == 0x2e || vk == 0x5d || vk == 0x6f || vk == 0xa3 || vk == 0xa5 {
		flags |= 1
	}
	if !down {
		flags |= 2
	}
	return inputEvent{kind: 1, words: [8]uint32{0: uint32(vk), 1: flags, 4: inputTag}}
}

func supportedKey(vk int) bool {
	switch vk {
	case 8, 9, 13, 0x1b, 32, 0x2d, 0x2e, 0x5d, 0x6a, 0x6b, 0x6d, 0x6e, 0x6f, 0xe2:
		return true
	}
	// Windows keys, system, IME and packet keys stay local.
	return vk >= 0x21 && vk <= 0x28 || vk >= '0' && vk <= '9' || vk >= 'A' && vk <= 'Z' ||
		vk >= 0x60 && vk <= 0x69 || vk >= 0x70 && vk <= 0x83 || vk >= 0xa0 && vk <= 0xa5 ||
		vk >= 0xba && vk <= 0xc0 || vk >= 0xdb && vk <= 0xde
}

type target int

const (
	initial target = iota
	motion
	pointer
	keyboard
)

type windowRole uint8

const (
	foregroundMotion windowRole = iota
	keyboardFocus
	pointerHit
)

// A settings window can be the foreground window when the user tries the
// seam for the first time. Permit transit and clicks on OTHER checked apps.
// Never type into or click our controls, including consent dialogs.
func allowOwnWindow(settings, window uintptr, role windowRole) bool {
	return settings != 0 && window == settings && role == foregroundMotion
}

type inputDevice interface {
	check(x, y int, t target) error
	position(x, y int) bool
	send(events []inputEvent) bool
}

// Input represents one accepted visit from the Mac. Only the UI thread owns
// this object and the host must close it on session expiry, lost consent,
// physical input, display changes, suspension, or emergency return.
type Input struct {
	device     inputDevice
	bounds     [4]int
	edge       string
	edgeReturn bool
	x, y       int
	buttons    [5]bool
	keys       [256]bool
}

func startInput(d inputDevice, r [4]int, edge string, pos float64) (*Input, error) {
	for _, n := range r {
		if n < -1<<20 || n > 1<<20 {
			return nil, errInput
		}
	}
	if r[2]-r[0] < 64 || r[3]-r[1] < 64 || math.IsNaN(pos) || pos < 0 || pos > 1 {
		return nil, errInput
	}
	s := &Input{device: d, bounds: r, edge: edge}
	s.x = r[0] + int(math.Round(pos*float64(r[2]-r[0]-1)))
	s.y = r[1] + int(math.Round(pos*float64(r[3]-r[1]-1)))
	switch edge {
	case "left":
		s.x = r[0] + 12
	case "right":
		s.x = r[2] - 13
	case "top":
		s.y = r[1] + 12
	case "bottom":
		s.y = r[3] - 13
	default:
		return nil, errInput
	}
	if err := d.check(s.x, s.y, initial); err != nil {
		return nil, err
	}
	if !d.position(s.x, s.y) {
		return nil, errInput
	}
	return s, nil
}

func (s *Input) check(t target) error {
	if s == nil || s.device == nil {
		return errInput
	}
	if err := s.device.check(s.x, s.y, t); err != nil {
		s.Close()
		return err
	}
	return nil
}

func (s *Input) Check() error { return s.check(motion) }
func (s *Input) stop() error  { s.Close(); return errInput }

// Enable only for a visit where both peers opted into edge switching.
func (s *Input) SetEdgeReturn(enabled bool) { s.edgeReturn = enabled }

func (s *Input) Move(dx, dy int) (float64, bool, error) {
	if dx < -8192 || dx > 8192 || dy < -8192 || dy > 8192 {
		return 0, false, s.stop()
	}
	if err := s.Check(); err != nil {
		return 0, false, err
	}
	x, y, r := s.x+dx, s.y+dy, s.bounds
	leaving := s.edge == "left" && x < r[0] || s.edge == "right" && x >= r[2] || s.edge == "top" && y < r[1] || s.edge == "bottom" && y >= r[3]
	s.x = min(r[2]-1, max(r[0], x))
	s.y = min(r[3]-1, max(r[1], y))
	if s.edgeReturn && leaving {
		pos := float64(s.y-r[1]) / float64(r[3]-r[1]-1)
		if s.edge == "top" || s.edge == "bottom" {
			pos = float64(s.x-r[0]) / float64(r[2]-r[0]-1)
		}
		s.Close()
		return pos, true, nil
	}
	if !s.device.position(s.x, s.y) {
		return 0, false, s.stop()
	}
	return 0, false, nil
}

func (s *Input) Button(button int, down bool) error {
	if button < 0 || button >= 5 {
		return s.stop()
	}
	if err := s.check(pointer); err != nil {
		return err
	}
	if s.buttons[button] == down {
		return nil
	}
	if !s.device.send([]inputEvent{mouseButton(button, down)}) {
		return s.stop()
	}
	s.buttons[button] = down
	return nil
}

func (s *Input) Scroll(x, y int) error {
	if x < -8192 || x > 8192 || y < -8192 || y > 8192 {
		return s.stop()
	}
	if err := s.check(pointer); err != nil {
		return err
	}
	if y != 0 && !s.device.send([]inputEvent{mouseEvent(0x0800, y)}) {
		return s.stop()
	}
	if x != 0 && !s.device.send([]inputEvent{mouseEvent(0x1000, x)}) {
		return s.stop()
	}
	return nil
}

func (s *Input) Key(vk int, down bool) error {
	if !supportedKey(vk) {
		return s.stop()
	}
	if err := s.check(keyboard); err != nil {
		return err
	}
	if !down && !s.keys[vk] || down && s.keys[vk] && vk >= 0xa0 && vk <= 0xa5 {
		return nil
	}
	if !s.device.send([]inputEvent{keyEvent(vk, down)}) {
		return s.stop()
	}
	s.keys[vk] = down
	return nil
}

// Release only keys and buttons owned by this visit, modifiers last.
// Closing a second time cannot disturb a later visit or a local press.
func (s *Input) Close() {
	if s == nil || s.device == nil {
		return
	}
	d := s.device
	s.device = nil
	var up []inputEvent
	for i, held := range s.buttons {
		if held {
			up = append(up, mouseButton(i, false))
		}
	}
	for vk, held := range s.keys {
		if held && (vk < 0xa0 || vk > 0xa5) {
			up = append(up, keyEvent(vk, false))
		}
	}
	for vk := 0xa0; vk <= 0xa5; vk++ {
		if s.keys[vk] {
			up = append(up, keyEvent(vk, false))
		}
	}
	s.buttons = [5]bool{}
	s.keys = [256]bool{}
	if len(up) > 0 {
		d.send(up)
	}
}
