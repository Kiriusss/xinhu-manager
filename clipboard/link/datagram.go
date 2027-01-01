package link

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/tls"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"sync"
	"time"
)

const motionProtocol = "xinhu-input/2"

// A lane is owned by one authenticated input connection. Only the Windows
// end can send. Visits, sequence numbers and reliable event boundaries are
// checked by the motion decoder after authentication, never by source IP alone.
type motionLane struct {
	conn *net.UDPConn
	aead cipher.AEAD
	from netip.AddrPort // set on the Mac only

	readMu sync.Mutex
	recv   []byte
	sendMu sync.Mutex
	retry  time.Time
	seals  uint64
}

// openDatagram runs under the input handshake deadline after the session
// binding has been verified. Each endpoint sends one TLS-protected port,
// using zero to decline. No UDP response is needed to start the TLS path.
func openDatagram(side *tls.Conn, server bool) (*motionLane, error) {
	cs := side.ConnectionState()
	if !cs.HandshakeComplete || cs.Version != tls.VersionTLS13 || cs.NegotiatedProtocol != motionProtocol {
		return nil, nil
	}
	var buf [2]byte
	if !server {
		if _, err := io.ReadFull(side, buf[:]); err != nil {
			return nil, err
		}
	}
	lane := bindMotion(side, server, binary.BigEndian.Uint16(buf[:]))
	var port uint16
	if lane != nil {
		port = lane.conn.LocalAddr().(*net.UDPAddr).AddrPort().Port()
	}
	binary.BigEndian.PutUint16(buf[:], port)
	if _, err := side.Write(buf[:]); err != nil {
		lane.close()
		return nil, err
	}
	if server {
		if _, err := io.ReadFull(side, buf[:]); err != nil {
			lane.close()
			return nil, err
		}
		remote := binary.BigEndian.Uint16(buf[:])
		if remote < 1024 {
			lane.close()
			return nil, nil
		}
		if lane != nil {
			lane.from = netip.AddrPortFrom(side.RemoteAddr().(*net.TCPAddr).AddrPort().Addr().Unmap(), remote)
		}
	}
	return lane, nil
}

func bindMotion(side *tls.Conn, server bool, port uint16) *motionLane {
	local, lok := side.LocalAddr().(*net.TCPAddr)
	remote, rok := side.RemoteAddr().(*net.TCPAddr)
	if !lok || !rok || (!server && port < 1024) {
		return nil
	}
	host, peer := local.IP.To4(), remote.IP.To4()
	if host == nil || peer == nil || host.IsUnspecified() || (!peer.IsPrivate() && !peer.IsLoopback()) {
		return nil
	}
	cs := side.ConnectionState()
	key, err := cs.ExportKeyingMaterial("EXPORTER-Xinhu-Motion-WindowsToMac-v1", nil, 32)
	if err != nil {
		return nil
	}
	block, err := aes.NewCipher(key)
	clear(key)
	if err != nil {
		return nil
	}
	gcm, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil
	}
	addr := &net.UDPAddr{IP: host}
	var conn *net.UDPConn
	if server {
		conn, err = net.ListenUDP("udp4", addr)
	} else {
		// A connected sender never listens on a wildcard or accepts a target
		// address from the network. Only the peer's port is negotiated.
		conn, err = net.DialUDP("udp4", addr, &net.UDPAddr{IP: peer, Port: int(port)})
	}
	if err != nil {
		return nil
	}
	if conn.LocalAddr().(*net.UDPAddr).Port < 1024 {
		conn.Close()
		return nil
	}
	return &motionLane{conn: conn, aead: gcm}
}

const motionWireSize = 32 + 12 + 16 // fixed snapshot, random nonce and tag

// send never queues stale motion. The caller still sends reliable checkpoints
// because successful local writes do not guarantee delivery.
func (m *motionLane) send(data [32]byte) bool {
	if m == nil || m.from.IsValid() || !m.sendMu.TryLock() {
		return false
	}
	defer m.sendMu.Unlock()
	now := time.Now()
	// NewGCMWithRandomNonce limits each key to 2^32 encryptions.
	if now.Before(m.retry) || m.seals >= 1<<32 {
		return false
	}
	m.seals++
	var buf [motionWireSize]byte
	b := m.aead.Seal(buf[:0], nil, data[:], nil)
	if m.conn.SetWriteDeadline(now.Add(time.Millisecond)) == nil {
		if n, err := m.conn.Write(b); err == nil && n == len(b) {
			return true
		}
	}
	m.retry = now.Add(250 * time.Millisecond)
	return false
}

func (m *motionLane) read() ([32]byte, error) {
	var out [32]byte
	if m == nil || !m.from.IsValid() {
		return out, net.ErrClosed
	}
	// A single reusable receive buffer covers every IPv4 datagram. This
	// avoids truncated prefixes and Windows WSAEMSGSIZE on oversized packets.
	m.readMu.Lock()
	defer m.readMu.Unlock()
	if m.recv == nil {
		m.recv = make([]byte, 65535)
	}
	for {
		n, from, err := m.conn.ReadFromUDPAddrPort(m.recv)
		if err != nil {
			return out, err
		}
		if n != motionWireSize || from != m.from {
			continue
		}
		if _, err := m.aead.Open(out[:0], nil, m.recv[:n], nil); err == nil {
			return out, nil
		}
	}
}

func (m *motionLane) close() {
	if m != nil {
		m.conn.Close()
	}
}
