package main

import "unsafe"

// Only the background and label hierarchy are drawn here. Native controls
// retain their focus rings, disabled state, keyboard and accessibility APIs.
type windowStyle struct {
	ready                                               bool
	secondary                                           map[uintptr]bool
	surface, canvas, ink, quiet, stroke, accent, online uintptr
}

func (s *windowStyle) init() {
	s.secondary = make(map[uintptr]bool)
	s.updateColors()
	s.ready = true
}

func (s *windowStyle) updateColors() {
	color := func(index uintptr) uintptr { c, _, _ := user.NewProc("GetSysColor").Call(index); return c }
	s.surface, s.canvas, s.ink = color(5), color(15), color(8)
	s.quiet, s.stroke, s.accent, s.online = s.ink, color(16), color(13), s.ink
	// Respect custom, dark and high-contrast palettes. Use restrained brand
	// colors only on the standard light Windows background.
	var hc struct {
		size, flags uint32
		scheme      uintptr
	}
	hc.size = uint32(unsafe.Sizeof(hc))
	ok, _, _ := user.NewProc("SystemParametersInfoW").Call(0x42, uintptr(hc.size), uintptr(unsafe.Pointer(&hc)), 0)
	if ok != 0 && hc.flags&1 == 0 && s.surface == 0xffffff && s.ink == 0 && s.canvas == 0xf0f0f0 {
		// Win32 COLORREF uses BGR byte order.
		s.canvas, s.ink, s.quiet = 0xf8f6f5, 0x372826, 0x685c58
		s.stroke, s.accent, s.online = 0xe9e4e2, 0x382bb8, 0x4a7114
	}
}

func (a *app) controlColors(dc, hwnd uintptr) uintptr {
	s := &a.ui
	color, background := s.ink, s.surface
	if s.secondary[hwnd] {
		color = s.quiet
	}
	if hwnd == a.status && a.connected() {
		color = s.online
	}
	if hwnd == a.code {
		color = s.accent
	}
	if hwnd == a.loginToggle {
		background = s.canvas
	}
	gdi.NewProc("SetTextColor").Call(dc, color)
	gdi.NewProc("SetBkColor").Call(dc, background)
	gdi.NewProc("SetDCBrushColor").Call(dc, background)
	brush, _, _ := gdi.NewProc("GetStockObject").Call(18) // DC_BRUSH
	return brush
}

func (a *app) paintSettings(dc uintptr) {
	if dc == 0 {
		return
	}
	s := &a.ui
	saved, _, _ := gdi.NewProc("SaveDC").Call(dc)
	if saved == 0 {
		return
	}
	defer gdi.NewProc("RestoreDC").Call(dc, saved)
	stock := gdi.NewProc("GetStockObject")
	pen, _, _ := stock.Call(19) // DC_PEN
	brush, _, _ := stock.Call(18)
	selectObject := gdi.NewProc("SelectObject")
	selectObject.Call(dc, pen)
	selectObject.Call(dc, brush)
	fill, outline := gdi.NewProc("SetDCBrushColor"), gdi.NewProc("SetDCPenColor")
	box := func(x1, y1, x2, y2, r int, bg, line uintptr) {
		fill.Call(dc, bg)
		outline.Call(dc, line)
		gdi.NewProc("RoundRect").Call(dc, a.px(x1), a.px(y1), a.px(x2), a.px(y2), a.px(r), a.px(r))
	}
	fill.Call(dc, s.canvas)
	bounds := rect{right: int32(a.px(panelWidth)), bottom: int32(a.px(panelHeight))}
	user.NewProc("FillRect").Call(dc, uintptr(unsafe.Pointer(&bounds)), brush)
	box(16, 12, 744, 143, 18, s.surface, s.stroke)
	box(16, 155, 374, 341, 18, s.surface, s.stroke)
	box(16, 353, 374, 491, 18, s.surface, s.stroke)
	box(386, 155, 744, 491, 18, s.surface, s.stroke)
	for _, mark := range [][2]int{{36, 171}, {36, 369}, {406, 171}} {
		x, y := mark[0], mark[1]
		box(x, y, x+4, y+16, 4, s.accent, s.accent)
	}
	outline.Call(dc, s.stroke)
	for _, line := range [][3]int{{36, 78, 724}, {406, 283, 724}, {406, 394, 724}} {
		gdi.NewProc("MoveToEx").Call(dc, a.px(line[0]), a.px(line[1]), 0)
		gdi.NewProc("LineTo").Call(dc, a.px(line[2]), a.px(line[1]))
	}
}
