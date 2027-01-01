package link

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"testing"
	"time"
)

// Pinned TLS and UDP are both confined to ephemeral IPv4 loopback sockets.
func motionTestTLS(t *testing.T, protocol string) (*tls.Conn, *tls.Conn) {
	t.Helper()
	endpoint := func() *activation {
		seed := make([]byte, ed25519.SeedSize)
		if _, err := rand.Read(seed); err != nil {
			t.Fatal(err)
		}
		pair, err := certificate(seed)
		if err != nil {
			t.Fatal(err)
		}
		return &activation{cert: pair}
	}
	s, c := endpoint(), endpoint()
	s.cred.Peer = c.cert.PrivateKey.(ed25519.PrivateKey).Public().(ed25519.PublicKey)
	c.cred.Peer = s.cert.PrivateKey.(ed25519.PrivateKey).Public().(ed25519.PublicKey)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialTimeout("tcp4", listener.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	server, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { server.Close() })
	mac := tls.Server(server, s.protocolConfig([]string{protocol}))
	win := tls.Client(client, c.protocolConfig([]string{protocol}))
	deadline := time.Now().Add(3 * time.Second)
	server.SetDeadline(deadline)
	client.SetDeadline(deadline)
	done := make(chan error, 1)
	go func() { done <- mac.Handshake() }()
	if err := win.Handshake(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	return mac, win
}

func motionTestPair(t *testing.T) (*motionLane, *motionLane) {
	t.Helper()
	mac, win := motionTestTLS(t, motionProtocol)
	done := make(chan error, 1)
	var receiver *motionLane
	go func() {
		var err error
		receiver, err = openDatagram(mac, true)
		done <- err
	}()
	sender, err := openDatagram(win, false)
	t.Cleanup(sender.close)
	e := <-done
	t.Cleanup(receiver.close)
	if e != nil || err != nil || receiver == nil || sender == nil {
		t.Fatal("failed to negotiate", err, e)
	}
	if receiver.from != sender.conn.LocalAddr().(*net.UDPAddr).AddrPort() || !receiver.from.Addr().IsLoopback() {
		t.Fatal("wrong UDP peer")
	}
	if err := receiver.conn.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	return receiver, sender
}

func TestDatagramDirectionAndClose(t *testing.T) {
	mac, win := motionTestPair(t)
	if mac.send([32]byte{}) {
		t.Fatal("sent from receiver")
	}
	if _, err := win.read(); !errors.Is(err, net.ErrClosed) {
		t.Fatal("read from sender")
	}
	sample := [32]byte{1, 2, 3, 31: 4}
	if !win.send(sample) {
		t.Fatal("send failed")
	}
	if data, err := mac.read(); err != nil || data != sample {
		t.Fatal("receive failed", err)
	}
	// An exhausted session key must force the reliable fallback.
	win.seals = 1 << 32
	if win.send(sample) {
		t.Fatal("exceeded random nonce message limit")
	}
	done := make(chan error, 1)
	go func() { _, err := mac.read(); done <- err }()
	mac.close()
	mac.close()
	select {
	case err := <-done:
		if !errors.Is(err, net.ErrClosed) {
			t.Fatal("receive did not close", err)
		}
	case <-time.After(time.Second):
		t.Fatal("stuck UDP reader")
	}
}

func TestDatagramOnlyAcceptsBoundAuthenticatedSnapshots(t *testing.T) {
	mac, win := motionTestPair(t)
	_, prior := motionTestPair(t)
	wrong := [32]byte{9}
	other, err := net.DialUDP("udp4", nil, mac.conn.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	valid := win.aead.Seal(nil, nil, wrong[:], nil)
	if _, err = other.Write(valid); err != nil {
		t.Fatal(err)
	}
	tampered := append([]byte(nil), valid...)
	tampered[0] ^= 1
	for _, bad := range [][]byte{
		{1}, valid[:len(valid)-1], append(valid, 0), append(valid, 0, 0, 0), tampered,
		prior.aead.Seal(nil, nil, wrong[:], nil),
	} {
		if _, err := win.conn.Write(bad); err != nil {
			t.Fatal(err)
		}
	}
	good := [32]byte{8}
	if !win.send(good) {
		t.Fatal("valid datagram not sent")
	}
	if data, err := mac.read(); err != nil || data != good {
		t.Fatal("wrong endpoint, length, key or tag accepted", err)
	}
	win.close()
	if win.send(good) {
		t.Fatal("used closed sender")
	}
}

func TestDatagramDeclineKeepsStreamAligned(t *testing.T) {
	for _, port := range []uint16{0, 1023} {
		mac, win := motionTestTLS(t, motionProtocol)
		var wire [3]byte
		binary.BigEndian.PutUint16(wire[:], port)
		wire[2] = 17
		if _, err := mac.Write(wire[:]); err != nil {
			t.Fatal(err)
		}
		lane, err := openDatagram(win, false)
		if err != nil || lane != nil {
			t.Fatal("sender ignored decline", err)
		}
		var resp [2]byte
		if _, err := io.ReadFull(mac, resp[:]); err != nil || resp != [2]byte{} {
			t.Fatal("no decline echo", err)
		}
		var next [1]byte
		if _, err := io.ReadFull(win, next[:]); err != nil || next[0] != 17 {
			t.Fatal("TLS stream not aligned", err)
		}
	}
	mac, win := motionTestTLS(t, "xinhu-input/1")
	if lane, err := openDatagram(mac, true); lane != nil || err != nil {
		t.Fatal("legacy listener", err)
	}
	if lane, err := openDatagram(win, false); lane != nil || err != nil {
		t.Fatal("legacy sender", err)
	}
}

func TestDatagramSenderDeclineAndHandshakeError(t *testing.T) {
	mac, win := motionTestTLS(t, motionProtocol)
	if _, err := win.Write([]byte{0, 0, 11}); err != nil {
		t.Fatal(err)
	}
	if lane, err := openDatagram(mac, true); lane != nil || err != nil {
		t.Fatal("server ignored decline", err)
	}
	var next [1]byte
	if _, err := io.ReadFull(mac, next[:]); err != nil || next[0] != 11 {
		t.Fatal("server lost TLS framing", err)
	}

	mac, win = motionTestTLS(t, motionProtocol)
	mac.NetConn().Close()
	if lane, err := openDatagram(win, false); lane != nil || err == nil {
		t.Fatal("truncated TLS negotiation left bridge active")
	}
}
