package main

import (
	"fmt"
	"image"
	"math"
	"unsafe"

	"xinhu/clipboard/winmedia"
)

type indicatorData struct {
	track         winmedia.Track
	cloud         bool
	cmd           uintptr
	volume, muted bool
	level         int
}

const cardMargin = 18

// A top-down premultiplied BGRA surface. Draw once per change; the only
// work during the short entrance/exit animation is a layered window update.
type cardSurface struct {
	dc, bitmap, previous uintptr
	width, height        int
	scale                float64
	pixels               []uint32
}

func (c *cardSurface) close() {
	if c.previous != 0 {
		gdi.NewProc("SelectObject").Call(c.dc, c.previous)
	}
	if c.dc != 0 {
		gdi.NewProc("DeleteDC").Call(c.dc)
	}
	if c.bitmap != 0 {
		gdi.NewProc("DeleteObject").Call(c.bitmap)
	}
	*c = cardSurface{}
}

func newSurface(width, height int, scale float64) *cardSurface {
	c := &cardSurface{width: width, height: height, scale: scale}
	c.dc, _, _ = gdi.NewProc("CreateCompatibleDC").Call(0)
	if c.dc == 0 {
		return nil
	}
	header := [11]uint32{40, uint32(c.width), uint32(-c.height), 1 | 32<<16}
	var ptr *uint32
	c.bitmap, _, _ = gdi.NewProc("CreateDIBSection").Call(c.dc, uintptr(unsafe.Pointer(&header[0])), 0, uintptr(unsafe.Pointer(&ptr)), 0, 0)
	if c.bitmap == 0 || ptr == nil {
		c.close()
		return nil
	}
	c.previous, _, _ = gdi.NewProc("SelectObject").Call(c.dc, c.bitmap)
	if c.previous == 0 || c.previous == ^uintptr(0) {
		c.previous = 0
		c.close()
		return nil
	}
	c.pixels = unsafe.Slice(ptr, c.width*c.height)
	return c
}

func renderCard(dpi int, d indicatorData) *cardSurface {
	w, h := 384, 112
	if d.volume {
		w, h = 302, 60
	}
	s := float64(max(72, min(dpi, 384))) / 96
	c := newSurface(int(math.Round(float64(w+2*cardMargin)*s)), int(math.Round(float64(h+2*cardMargin)*s)), s)
	if c == nil {
		return nil
	}
	c.drawBackdrop(float64(w), float64(h), d.volume)
	if d.volume {
		c.volumeArt(d)
	} else {
		c.songArt(d)
	}
	return c
}

func (c *cardSurface) coord(v int) int {
	return int(math.Round(float64(v+cardMargin) * c.scale))
}

// Colors are 0xRRGGBB in the opaque interior.
func tint(a, b uint32, t float64) uint32 {
	w := uint32(min(1.0, max(0.0, t)) * 256)
	rb := ((a&0xff00ff)*(256-w) + (b&0xff00ff)*w) >> 8
	g := ((a&0xff00)*(256-w) + (b&0xff00)*w) >> 8
	return 0xff000000 | rb&0xff00ff | g&0xff00
}

func roundDistance(x, y, w, h, r float64) float64 {
	dx, dy := math.Abs(x-w/2)-w/2+r, math.Abs(y-h/2)-h/2+r
	return math.Sqrt(max(0.0, dx)*max(0.0, dx)+max(0.0, dy)*max(0.0, dy)) + min(0.0, max(dx, dy)) - r
}

func (c *cardSurface) drawBackdrop(w, h float64, compact bool) {
	r := 24.0
	if compact {
		r = 26
	}
	for py := 0; py < c.height; py++ {
		y := (float64(py)+0.5)/c.scale - cardMargin
		for px := 0; px < c.width; px++ {
			x := (float64(px)+0.5)/c.scale - cardMargin
			i := py*c.width + px
			dist := roundDistance(x, y, w, h, r)
			edge := 0.5 - dist*c.scale
			if edge < 1 {
				d := max(0.0, roundDistance(x, y-4, w, h, r))
				c.pixels[i] = uint32(88*math.Exp(-d*d/76)) << 24
				if edge <= 0 {
					continue
				}
			}
			u, v := x/w, y/h
			bg := tint(0x292739, 0x171722, u*.65+v*.35)
			bg = tint(bg, 0x834a60, .52*max(0.0, 1-u*2.15-v*.62))
			bg = tint(bg, 0x463f72, .38*max(0.0, u*1.45+v*.63-1.08))
			bg = tint(bg, 0xf1ddff, (.09+.12*(1-v))*max(0.0, 1.32+dist*c.scale))
			if edge < 1 {
				alpha := c.pixels[i] >> 24
				c.pixels[i] = tint(0, bg, edge)&0xffffff | (alpha+uint32(float64(255-alpha)*edge))<<24
			} else {
				c.pixels[i] = bg
			}
		}
	}
}

func (c *cardSurface) shape(x, y, w, h, r float64, color uint32) {
	s := c.scale
	for j := int((y+cardMargin)*s) - 1; j <= int((y+h+cardMargin)*s)+1; j++ {
		for i := int((x+cardMargin)*s) - 1; i <= int((x+w+cardMargin)*s)+1; i++ {
			d := roundDistance((float64(i)+.5)/s-cardMargin-x, (float64(j)+.5)/s-cardMargin-y, w, h, r)
			if alpha := .5 - d*s; alpha > 0 {
				k := j*c.width + i
				c.pixels[k] = tint(c.pixels[k], color, alpha)
			}
		}
	}
}

// A sunset sleeve for players without cover art. No artwork lookup leaves
// the machine, even if a title looks like a path or a web address.
func sleeve(x, y, resolution float64) uint32 {
	bg := tint(0x514086, 0xff9d86, y*1.42)
	bg = tint(bg, 0xffe6be, .5+(.145-math.Hypot(x-.66, y-.37))*resolution)
	bg = tint(bg, 0x914d73, .5+(y-.60-.062*math.Sin(7*x)-.025*math.Cos(19*x))*resolution)
	bg = tint(bg, 0x553960, .5+(y-.71+.08*math.Cos(x*5)-.014*math.Cos(24*x))*resolution)
	bg = tint(bg, 0x292039, .5+(y-.84-.08*math.Sin(x*6-.7))*resolution)
	return bg
}

func (c *cardSurface) coverArt(im image.Image) {
	var bounds image.Rectangle
	var side int
	if im != nil {
		bounds = im.Bounds()
		side = min(bounds.Dx(), bounds.Dy())
	}
	for py := c.coord(13); py < c.coord(99); py++ {
		y := (float64(py)+.5)/c.scale - cardMargin
		for px := c.coord(13); px < c.coord(116); px++ {
			x := (float64(px)+.5)/c.scale - cardMargin
			i := py*c.width + px
			// Visible grooves on the record peeking out from the sleeve.
			r := math.Hypot(x-72, y-56)
			if a := .5 + (40-r)*c.scale; a > 0 {
				light := max(0.0, 1-math.Abs(y-47)/12)
				groove := .08 + .45*light + .12*math.Sin(r*3.6)
				ink := tint(0x0b0a11, 0x675f73, groove)
				if r > 39.1 {
					ink = 0x605c6b
				}
				c.pixels[i] = tint(c.pixels[i], ink, a)
			}
			d := roundDistance(x-16, y-16, 80, 80, 14)
			if a := .5 - d*c.scale; a > 0 {
				u, v := max(0.0, (x-16)/80), max(0.0, (y-16)/80)
				var rgb uint32
				if side > 0 {
					ix := bounds.Min.X + (bounds.Dx()-side)/2 + min(side-1, int(u*float64(side)))
					iy := bounds.Min.Y + (bounds.Dy()-side)/2 + min(side-1, int(v*float64(side)))
					rr, gg, bb, _ := im.At(ix, iy).RGBA()
					rgb = (rr>>8)<<16 | (gg>>8)<<8 | bb>>8
				} else {
					rgb = sleeve(u, v, 80*c.scale)
				}
				rgb = tint(rgb, 0xffffff, .19*max(0.0, 1.15+d*c.scale))
				c.pixels[i] = tint(c.pixels[i], rgb, a)
			}
		}
	}
}

func (c *cardSurface) label(text string, x, y, w, h, size, weight int, rgb uint32, align uintptr) {
	if text == "" {
		return
	}
	// Downsample a grayscale glyph mask. Subpixel ClearType fringes and
	// GDI's undefined alpha must not leak onto the layered background.
	left, top := c.coord(x), c.coord(y)
	mask := newSurface((c.coord(x+w)-left)*2, (c.coord(y+h)-top)*2, 2*c.scale)
	if mask == nil {
		return
	}
	defer mask.close()
	clear(mask.pixels)
	f, _, _ := gdi.NewProc("CreateFontW").Call(uintptr(-int32(math.Round(float64(size)*mask.scale))), 0, 0, 0, uintptr(weight), 0, 0, 0, 1, 0, 0, 4, 0, uintptr(unsafe.Pointer(str("Microsoft YaHei UI"))))
	if f == 0 {
		return
	}
	defer gdi.NewProc("DeleteObject").Call(f)
	sel := gdi.NewProc("SelectObject")
	old, _, _ := sel.Call(mask.dc, f)
	defer sel.Call(mask.dc, old)
	gdi.NewProc("SetBkMode").Call(mask.dc, 1)
	gdi.NewProc("SetTextColor").Call(mask.dc, 0xffffff)
	box := rect{right: int32(mask.width), bottom: int32(mask.height)}
	// Single line, vertically centered, literal ampersands and ellipsis.
	user.NewProc("DrawTextW").Call(mask.dc, uintptr(unsafe.Pointer(str(text))), ^uintptr(0), uintptr(unsafe.Pointer(&box)), 0x8824|align)
	gdi.NewProc("GdiFlush").Call()
	for j := 0; j < mask.height; j += 2 {
		for i := 0; i < mask.width; i += 2 {
			dst := (top+j/2)*c.width + left + i/2
			src := j*mask.width + i
			p := mask.pixels
			coverage := (p[src] & 255) + (p[src+1] & 255) + (p[src+mask.width] & 255) + (p[src+mask.width+1] & 255)
			if coverage != 0 {
				c.pixels[dst] = tint(c.pixels[dst], rgb, float64(coverage)/1020)
			}
		}
	}
}

func (c *cardSurface) songArt(d indicatorData) {
	t := d.track
	c.coverArt(t.Cover)
	source := "Windows 媒体"
	if d.cloud {
		source = "网易云音乐"
	}
	status := "媒体控制"
	if t.Playing {
		status = "正在播放"
	} else if t.Paused {
		status = "已暂停"
	}
	if d.cmd == 11 {
		status = "下一首"
	} else if d.cmd == 12 {
		status = "上一首"
	}
	if t.Title == "" {
		t.Title = map[uintptr]string{11: "下一首", 12: "上一首", 14: "播放 / 暂停"}[d.cmd]
		t.Artist = "未获取到曲目信息"
	}
	c.shape(299, 14, 69, 23, 11.5, 0x413747)
	if t.Paused {
		c.shape(130, 21, 3, 11, 1.5, 0xffbaa3)
		c.shape(136, 21, 3, 11, 1.5, 0xffbaa3)
	} else {
		for i, h := range []float64{6, 12, 8, 15, 7} {
			c.shape(126+float64(i)*3.65, 26.5-h/2, 2.25, h, 1.125, 0xffb49e)
		}
	}
	c.label(source, 150, 14, 140, 24, 12, 500, 0xffbea9, 0)
	c.label(status, 300, 13, 67, 24, 12, 500, 0xffd0c5, 1)
	c.label(t.Title, 125, 37, 241, 32, 21, 650, 0xfdfbff, 0)
	c.label(t.Artist, 126, 70, 239, 24, 14, 400, 0xc9c4d4, 0)
}

func (c *cardSurface) volumeArt(d indicatorData) {
	col := uint32(0xffc4aa)
	c.shape(15, 12, 36, 36, 18, 0x473447)
	c.shape(23, 26.5, 5, 7, 1, col)
	for y := c.coord(21); y < c.coord(40); y++ {
		for x := c.coord(26); x < c.coord(33); x++ {
			u := (float64(x)+.5)/c.scale - cardMargin
			v := math.Abs((float64(y)+.5)/c.scale - cardMargin - 30)
			a := .5 + c.scale*min(31.5-u, (3.5+.85*(u-26)-v)/1.31)
			i := y*c.width + x
			c.pixels[i] = tint(c.pixels[i], col, a)
		}
	}
	if d.muted || d.level == 0 {
		for i := 0; i <= 6; i++ {
			for _, dy := range []int{i - 3, 3 - i} {
				c.shape(float64(35+i), float64(29+dy), 1.5, 1.5, .75, col)
			}
		}
	} else {
		for _, r := range []float64{6, 10} {
			for i := -14; i <= 14; i++ {
				a := float64(i) * .052
				c.shape(31+r*math.Cos(a), 29+r*math.Sin(a), 1.65, 1.65, .825, col)
			}
		}
	}
	c.shape(63, 27, 166, 6, 3, 0x524d62)
	if d.level > 0 && !d.muted {
		width := max(6.0, 1.66*float64(d.level))
		c.shape(63, 27, width, 6, 3, col)
	}
	label := fmt.Sprintf("%d%%", d.level)
	if d.muted {
		label = "静音"
	}
	c.label(label, 233, 13, 52, 34, 16, 600, 0xfdfbff, 2)
}
