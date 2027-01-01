package link

import (
	"context"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"time"
)

// Only the paired server offers migration. The installed Windows client
// already tries every advertised LAN address before its reconnect delay.
type routePort struct {
	name string
	addr netip.Prefix
}

func routePorts() ([]routePort, error) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	var ports []routePort
	for _, i := range ifaces {
		if i.Flags&net.FlagUp == 0 || i.Flags&net.FlagRunning == 0 || i.Flags&net.FlagLoopback != 0 {
			continue
		}
		list, e := i.Addrs()
		if e != nil {
			continue
		}
		for _, x := range list {
			p, e := netip.ParsePrefix(x.String())
			if e == nil && p.Addr().Is4() && (p.Addr().IsPrivate() || tailscale.Contains(p.Addr())) {
				ports = append(ports, routePort{i.Name, p})
			}
		}
	}
	return ports, nil
}

type routeSample struct {
	device    string
	wired     bool
	candidate string
}

func chooseWired(ports []routePort, ethernet map[string]bool, local, remote string) routeSample {
	var r routeSample
	peerIP, err := netip.ParseAddr(remote)
	if err != nil || !peerIP.Is4() || !peerIP.IsPrivate() {
		return r
	}
	for _, p := range ports {
		if p.addr.Addr() == peerIP {
			return routeSample{}
		}
		if p.addr.Addr().String() == local {
			r.device = p.name
			r.wired = ethernet[p.name]
		}
	}
	// Never switch between two healthy Ethernet ports. A different LAN,
	// an overlay or a host route must not preempt this desktop.
	if r.device == "" || r.wired || !strings.HasPrefix(r.device, "en") {
		return r
	}
	for _, p := range ports {
		ip := p.addr.Addr()
		if p.name != r.device && ethernet[p.name] && ip.IsPrivate() && p.addr.Contains(peerIP) && p.addr.Bits() > 0 {
			r.candidate = ip.String()
			break
		}
	}
	return r
}

// Network and media discovery never runs on the input or transfer loops.
// Re-query the hardware inventory only when the set of usable addresses
// changes or at a low rate to catch late carrier changes.
func watchRoute(ctx context.Context, local, remote string) <-chan routeSample {
	ch := make(chan routeSample)
	go func() {
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		var last []routePort
		var ethernet map[string]bool
		var retry time.Time
		for ctx.Err() == nil {
			ports, err := routePorts()
			if err == nil && (!slices.Equal(last, ports) || !time.Now().Before(retry)) {
				last = ports
				ethernet = wiredInterfaces()
				retry = time.Now().Add(30 * time.Second)
				if ethernet == nil {
					retry = time.Now().Add(5 * time.Second)
				}
			}
			sample := chooseWired(ports, ethernet, local, remote)
			select {
			case ch <- sample:
			case <-ctx.Done():
				return
			}
			select {
			case <-tick.C:
			case <-ctx.Done():
				return
			}
		}
	}()
	return ch
}

type wiredPreference struct {
	// owned by activation.run across successive sessions
	target, peer string
	until        time.Time
}

func (p wiredPreference) deferOther(now time.Time, bound []string, local, remote string) bool {
	return p.target != "" && now.Before(p.until) && remote == p.peer && local != p.target && slices.Contains(bound, p.target)
}

// Hold/enter/accept refresh this guard even for a stationary mouse. A
// missing release times out, so it cannot disable migration forever.
type routeActivity struct{ last atomic.Pointer[time.Time] }

func (b *routeActivity) touch(kind string) {
	switch kind {
	case "enter", "accept", "hold", "leave", "return", "renter", "raccept", "rhold", "rleave", "rreturn", "button", "key", "scroll", "rbutton", "rkey", "rscroll", "capture", "action", "pcm":
		now := time.Now()
		b.last.Store(&now)
	}
}
func (b *routeActivity) busy(now time.Time) bool {
	t := b.last.Load()
	return t != nil && now.Sub(*t) < 2*time.Second
}

type migration struct {
	target                      string
	since, announced, busyUntil time.Time
	last                        routeSample
}

func (m *migration) announce(ip string, now time.Time) {
	if ip == m.target && m.announced.IsZero() {
		m.announced = now
	}
}

func (m *migration) consider(now time.Time, s routeSample, pref *wiredPreference, remote string, busy bool) (advertise, switchNow bool) {
	if s.device == "" {
		m.target, m.since = "", time.Time{}
		return false, false
	}
	if s.wired {
		*pref = wiredPreference{}
		m.target, m.since = "", time.Time{}
		return false, false
	}
	if m.since.IsZero() || s.candidate != m.target {
		m.target, m.since, m.announced = s.candidate, now, time.Time{}
	}
	if m.target == "" {
		if now.Sub(m.since) >= 3*time.Second {
			*pref = wiredPreference{}
		}
		return false, false
	}
	// One attempt per unchanged candidate. If the peer cannot reach the
	// wired listener, keep the recovered Wi-Fi session, without oscillation.
	if pref.target == m.target && pref.peer == remote {
		return false, false
	}
	if m.announced.IsZero() {
		return true, false
	}
	if now.Sub(m.since) < 2*time.Second || now.Sub(m.announced) < time.Second || busy || now.Before(m.busyUntil) {
		return false, false
	}
	*pref = wiredPreference{m.target, remote, now.Add(6 * time.Second)}
	return false, true
}

func (t *transfers) migratingBusy() bool {
	return t.txID != 0 || t.rxID != 0 || t.stopPacking != nil || t.ready != nil || t.tx != nil || t.rx != nil || t.streaming || len(t.pending) > 0
}
