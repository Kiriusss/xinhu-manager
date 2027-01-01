package main

import (
	"testing"
	"unsafe"
	"xinhu/clipboard/cmd/windows/internal/desk"
)

type fakeForegroundMouse struct {
	current, full                           rect
	target                                  uintptr
	registrations, removals, pins, releases int
	fail                                    string
}

func (d *fakeForegroundMouse) mouse(hwnd uintptr) bool {
	if hwnd == 0 {
		d.removals++
	} else {
		if d.fail == "register" {
			return false
		}
		d.registrations++
		if d.fail == "changed" {
			d.current = rect{0, 0, 30, 30}
		}
	}
	d.target = hwnd
	return true
}
func (d *fakeForegroundMouse) clip() (rect, bool) { return d.current, d.fail != "query" }
func (d *fakeForegroundMouse) set(r *rect) bool {
	if r == nil {
		d.releases++
		d.current = d.full
		return true
	}
	if d.fail == "pin" {
		return false
	}
	d.pins++
	d.current = *r
	return true
}

func TestForegroundMouseABI(t *testing.T) {
	if unsafe.Sizeof(mouseReport{}) != 48 || unsafe.Offsetof(mouseReport{}.dx) != 36 || unsafe.Offsetof(mouseReport{}.dy) != 40 {
		t.Fatal("unexpected RAWMOUSE layout")
	}
}

func TestForegroundMouseLifetime(t *testing.T) {
	layout := []desk.Bounds{{Left: 0, Top: 0, Right: 3840, Bottom: 2160}, {Left: -1280, Top: -720, Right: 0, Bottom: 0}}
	full := rect{-1280, -720, 3840, 2160}
	anchor := desk.Point{X: -400, Y: -390}
	for _, fail := range []string{"", "register", "pin", "query", "changed", "prior", "lost", "released"} {
		d := &fakeForegroundMouse{current: full, full: full, fail: fail}
		foreign := rect{0, 0, 30, 30}
		if fail == "prior" {
			d.current = foreign
		}
		var p pointerSession
		ok := p.start(d, 11, layout, anchor)
		if ok != (fail == "" || fail == "lost" || fail == "released") {
			t.Fatalf("%s: start=%v", fail, ok)
		}
		if ok {
			if !p.ownsPin() || d.target != 11 || d.pins != 1 || d.current != (rect{-400, -390, -399, -389}) {
				t.Fatalf("%s: incorrect pin", fail)
			}
			if p.start(d, 77, layout, anchor) {
				t.Fatal("duplicate acquisition")
			}
			p.motion.Add(0, 12, 24, p.primary, p.desktop)
			if fail == "lost" {
				d.current = foreign
			} else if fail == "released" {
				d.current = full
			}
		}
		if restore := p.stop(); restore != (fail == "" || fail == "released") {
			t.Fatalf("%s: unsafe restoration %v", fail, restore)
		}
		if p.stop() || p.ownsPin() || p.motion.Take(96) != (desk.Point{}) || d.target != 0 || d.registrations != d.removals {
			t.Fatalf("%s: retained state %+v", fail, d)
		}
		if fail == "lost" || fail == "changed" || fail == "prior" {
			if d.current != foreign || d.releases != 0 {
				t.Fatalf("%s: overwrote another app's clip %+v", fail, d)
			}
		} else if d.current != full || (fail == "" && d.releases != 1) {
			t.Fatalf("%s: not released %+v", fail, d)
		}
	}
}
