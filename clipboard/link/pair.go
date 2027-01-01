package link

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"strings"
	"time"
)

func certificate(seed []byte) (tls.Certificate, error) {
	key := ed25519.NewKeyFromSeed(seed)
	// TLS proves possession of the private key. The exact public key, rather
	// than a CA, hostname or certificate lifetime, identifies a paired device.
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(1, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, key.Public(), key)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, err
}

var errPeer = errors.New("peer identity rejected")

func (a *activation) tlsConfig() *tls.Config {
	// v2 adds files. v3 raises the PNG byte limit and acknowledges
	// clipboard writes. Older peers never see frames they cannot parse.
	protocols := []string{"xinhu-clip/4", "xinhu-clip/3", "xinhu-clip/2", "xinhu-clip/1"}
	if a.pairing() {
		protocols = []string{"xinhu-clip-pair/4", "xinhu-clip-pair/3", "xinhu-clip-pair/2", "xinhu-clip-pair/1"}
	}
	return a.protocolConfig(protocols)
}
func (a *activation) protocolConfig(protocols []string) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13, SessionTicketsDisabled: true,
		Certificates: []tls.Certificate{a.cert},
		NextProtos:   protocols,
		ClientAuth:   tls.RequireAnyClientCert,
		// This is a two-device pin, not a Web PKI connection. Only the explicit
		// pairing flow can use an unknown key; it requires a check on both ends.
		InsecureSkipVerify: true,
		VerifyConnection: func(cs tls.ConnectionState) error {
			if !slices.Contains(protocols, cs.NegotiatedProtocol) || len(cs.PeerCertificates) != 1 {
				return errPeer
			}
			key, ok := cs.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
			if !ok || (!a.pairing() && !bytes.Equal(a.cred.Peer, key)) {
				return errPeer
			}
			return nil
		},
	}
}

// Show a code derived from this TLS session and *both* endpoint keys. No
// code is transmitted. Both users must confirm before any data is accepted.
func (a *activation) approve(conn *tls.Conn) error {
	cs := conn.ConnectionState()
	remote := cs.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
	local := a.cert.PrivateKey.(ed25519.PrivateKey).Public().(ed25519.PublicKey)
	first, second := local, remote
	if a.server {
		first, second = remote, local
	}
	binding := append(bytes.Clone(first), second...)
	raw, err := cs.ExportKeyingMaterial("EXPORTER-XinhuClipboard-Pair-v1", binding, 8)
	if err != nil {
		return err
	}
	code := fmt.Sprintf("%06d", binary.BigEndian.Uint64(raw)%1000000)
	ev := Event{Event: "state", Status: "confirm", Code: code, Address: peer(conn), Message: "仅在两端验证码相同时确认"}
	a.notify(ev)
	approved := make(chan error, 1)
	go func() {
		_, err := readFrame(conn, approveFrame)
		approved <- err
	}()
	localOK, remoteOK := false, false
	timer := time.NewTimer(time.Until(a.until))
	defer timer.Stop()
	for !localOK || !remoteOK {
		select {
		case <-a.ctx.Done():
			return a.ctx.Err()
		case <-timer.C:
			return context.DeadlineExceeded
		case ack := <-approved:
			if ack != nil {
				return ack
			}
			remoteOK = true
		case entered := <-a.confirm:
			if entered != code || localOK {
				continue
			}
			if err := writeFrame(conn, approveFrame, nil); err != nil {
				return err
			}
			localOK = true
			ev.Status = "pairing"
			ev.Message = "等待另一端确认"
			a.notify(ev)
		}
	}
	a.cred.Peer = bytes.Clone(remote)
	return nil
}

// Confirm the peer finished its handshake before declaring connected. In
// TLS 1.3 the client handshake alone doesn't imply client authentication
// succeeded on the server. No clipboard frames are legal in this phase.
func (a *activation) exchange(conn *tls.Conn) error {
	raw := conn.NetConn()
	stop := context.AfterFunc(a.ctx, func() { raw.Close() })
	defer stop()
	deadline := time.Now().Add(10 * time.Second)
	if a.pairing() {
		deadline = a.until
	}
	conn.SetDeadline(deadline)
	if a.pairing() {
		if err := a.approve(conn); err != nil {
			return err
		}
	}
	if err := a.ready(conn); err != nil {
		return err
	}
	a.until = time.Time{}
	proto := conn.ConnectionState().NegotiatedProtocol
	v3 := strings.HasSuffix(proto, "/4") || strings.HasSuffix(proto, "/3")
	v2 := v3 || strings.HasSuffix(proto, "/2")
	peerFiles := false
	if v2 {
		conn.SetDeadline(time.Now().Add(10 * time.Second))
		var err error
		if peerFiles, err = a.negotiateFiles(conn); err != nil {
			return err
		}
	}
	conn.SetDeadline(time.Time{})
	return a.sync(conn, v2, v3, peerFiles)
}

func (a *activation) advertise(conn *tls.Conn) error {
	ips := a.local()
	if !a.validAddresses(ips) {
		return errConnect
	}
	return writeFrame(conn, addressFrame, []byte(strings.Join(ips, ",")))
}

func (a *activation) ready(conn *tls.Conn) error {
	if a.server {
		if err := a.advertise(conn); err != nil {
			return err
		}
		if _, err := readFrame(conn, readyFrame); err != nil {
			return err
		}
		if a.pairing() {
			if err := a.persist(); err != nil {
				return err
			}
		}
		if err := writeFrame(conn, readyFrame, nil); err != nil {
			if a.pairing() && a.save(nil) != nil {
				return errStore
			}
			return err
		}
		return nil
	}
	msg, err := readFrame(conn, addressFrame)
	if err != nil {
		return err
	}
	changed, err := a.updateAddresses(msg.data, peer(conn))
	if err != nil {
		return err
	}
	if a.pairing() || changed {
		if err := a.persist(); err != nil {
			return err
		}
	}
	if err = writeFrame(conn, readyFrame, nil); err == nil {
		_, err = readFrame(conn, readyFrame)
	}
	if err != nil && a.pairing() && a.save(nil) != nil {
		return errStore
	}
	return err
}

// pairID is a local preference key. It is only computed after the TLS
// handshake and approval. Rotating either public identity invalidates it.
// Session leases and current permissions are never identified by this ID.
func (a *activation) pairID() string {
	key, ok := a.cert.PrivateKey.(ed25519.PrivateKey)
	if !ok || len(key) != ed25519.PrivateKeySize || len(a.cred.Peer) != ed25519.PublicKeySize {
		return ""
	}
	mac, win := key.Public().(ed25519.PublicKey), a.cred.Peer
	if !a.server {
		mac, win = win, mac
	}
	hash := sha256.New()
	hash.Write([]byte("Xinhu pair preferences v1\x00"))
	hash.Write(mac)
	hash.Write(win)
	return hex.EncodeToString(hash.Sum(nil))
}
