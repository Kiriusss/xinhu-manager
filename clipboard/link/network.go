package link

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/netip"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

var (
	tailscale  = netip.MustParsePrefix("100.64.0.0/10")
	errBind    = errors.New("no private interface")
	errConnect = errors.New("connection unavailable")
)

const maxAddresses = 12

func interfaces() []netip.Prefix {
	var addrs []netip.Prefix
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addresses, _ := iface.Addrs()
		for _, addr := range addresses {
			prefix, err := netip.ParsePrefix(addr.String())
			ip := prefix.Addr()
			if err == nil && ip.Is4() && (ip.IsPrivate() || tailscale.Contains(ip)) {
				addrs = append(addrs, prefix)
			}
		}
	}
	return addrs
}

func localAddresses() []string {
	var addrs []string
	for _, prefix := range interfaces() {
		addrs = append(addrs, prefix.Addr().String())
	}
	return ordered(addrs)
}

// Preserve the first candidate in each class. Reserve a slot for Tailscale
// even if a host has many virtual LAN interfaces.
func ordered(raw []string) []string {
	var lan, tail []string
	for _, s := range raw {
		addr, _ := netip.ParseAddr(s)
		if tailscale.Contains(addr) {
			if !slices.Contains(tail, s) {
				tail = append(tail, s)
			}
		} else if !slices.Contains(lan, s) {
			lan = append(lan, s)
		}
	}
	reserve := min(len(tail), 2)
	result := append(lan[:min(len(lan), maxAddresses-reserve)], tail...)
	return result[:min(len(result), maxAddresses)]
}

func (a *activation) endpoint(ip string) string {
	return net.JoinHostPort(ip, strconv.Itoa(a.port))
}

// Only bind specific private IPv4 interfaces, never a wildcard listener.
// Additional candidates are ignored once one TLS handshake has succeeded.
func (a *activation) accept(ctx context.Context) (*tls.Conn, error) {
	for ctx.Err() == nil {
		addresses := a.local()
		if len(addresses) == 0 {
			return nil, errBind
		}
		conn, err := a.listenSet(ctx, addresses)
		if conn != nil || err != nil {
			return conn, err
		}
		// Network addresses changed while waiting.
	}
	return nil, ctx.Err()
}

func (a *activation) listenSet(ctx context.Context, addresses []string) (*tls.Conn, error) {
	incoming := make(chan net.Conn)
	quit := make(chan struct{})
	defer close(quit)
	var bound []string
	for _, ip := range addresses {
		if !a.allowed(ip) {
			continue
		}
		listener, err := net.Listen("tcp4", a.endpoint(ip))
		if err != nil {
			continue
		}
		defer listener.Close()
		bound = append(bound, ip)
		go func() {
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}
				if !a.allowed(peer(conn)) {
					conn.Close()
					continue
				}
				select {
				case incoming <- conn:
				case <-quit:
					conn.Close()
					return
				}
			}
		}()
	}
	if len(bound) == 0 {
		return nil, errBind
	}
	ev := state("waiting", "等待 Windows 连接")
	if a.pairing() {
		ev = state("pairing", "请在 Windows 输入下方任一地址，3 分钟内完成配对")
	}
	ev.Address = strings.Join(bound, ",")
	a.notify(ev)
	// Detect a DHCP address appearing while Windows is already retrying.
	refresh := 10 * time.Second
	if a.watch != nil && !a.pairing() {
		refresh = 2 * time.Second
	}
	ticker := time.NewTicker(refresh)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-ticker.C:
			if !slices.Equal(a.local(), addresses) || len(bound) != len(addresses) {
				return nil, nil
			}
		case raw := <-incoming:
			// The previous address is first in the Windows cache. Decline
			// it briefly only for this peer and only if we bound the preferred
			// address too. The client then tries the next address immediately.
			if !a.pairing() && a.preference.deferOther(time.Now(), bound, raw.LocalAddr().(*net.TCPAddr).IP.String(), peer(raw)) {
				raw.Close()
				continue
			}
			conn := tls.Server(raw, a.tlsConfig())
			if handshake(ctx, conn) == nil {
				return conn, nil
			}
			raw.Close()
		}
	}
}

func handshake(ctx context.Context, conn *tls.Conn) error {
	limit, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	return conn.HandshakeContext(limit)
}

func (a *activation) dial(ctx context.Context) (*tls.Conn, error) {
	if a.pairing() {
		a.notify(Event{Event: "state", Status: "pairing", Address: a.cred.Addresses[0], Message: "正在连接 Mac"})
	} else {
		a.notify(state("waiting", "正在连接 Mac"))
	}
	// Check likely local LAN addresses first, then Tailscale. Keep other
	// private addresses last so stale VPN routes don't delay normal use.
	addresses := slices.Clone(a.cred.Addresses)
	if len(addresses) > 1 {
		local := interfaces()
		priority := func(s string) int {
			addr, _ := netip.ParseAddr(s)
			if tailscale.Contains(addr) {
				return 1
			}
			for _, prefix := range local {
				if prefix.Contains(addr) {
					return 0
				}
			}
			return 2
		}
		sort.SliceStable(addresses, func(i, j int) bool { return priority(addresses[i]) < priority(addresses[j]) })
	}
	dialer := net.Dialer{Timeout: 1500 * time.Millisecond}
	for _, ip := range addresses {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		raw, err := dialer.DialContext(ctx, "tcp4", a.endpoint(ip))
		if err != nil {
			continue
		}
		conn := tls.Client(raw, a.tlsConfig())
		if handshake(ctx, conn) == nil {
			return conn, nil
		}
		raw.Close()
	}
	return nil, errConnect
}

func (a *activation) updateAddresses(data []byte, current string) (bool, error) {
	next := strings.Split(string(data), ",")
	if !a.validAddresses(next) {
		return false, errFrame
	}
	// Retain a previously learned Tailscale route during temporary VPN loss.
	for _, s := range a.cred.Addresses {
		ip, _ := netip.ParseAddr(s)
		if tailscale.Contains(ip) {
			next = append(next, s)
		}
	}
	next = ordered(append([]string{current}, next...))
	if slices.Equal(a.cred.Addresses, next) {
		return false, nil
	}
	a.cred.Addresses = next
	return true, nil
}
