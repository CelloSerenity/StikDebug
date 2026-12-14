package main

import "C"

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/xen0bit/veepin/openvpn"
)

type reflector struct {
	queue   chan []byte
	done    chan struct{}
	packets atomic.Uint64
}

func (r *reflector) Name() string { return "loopback" }
func (r *reflector) Close() error { close(r.done); return nil }
func (r *reflector) Read(b []byte) (int, error) {
	select {
	case <-r.done:
		return 0, io.EOF
	case p := <-r.queue:
		return copy(b, p), nil
	}
}

func (r *reflector) Write(p []byte) (int, error) {
	if len(p) < 20 || p[0]>>4 != 4 || p[0]&15 < 5 || int(p[0]&15)*4 > len(p) ||
		int(binary.BigEndian.Uint16(p[2:4])) != len(p) || !bytes.Equal(p[16:20], []byte{10, 7, 0, 1}) {
		return len(p), nil
	}
	// The pump verifies the source against the authenticated session. Swapping
	// the addresses preserves both IPv4 and transport checksums.
	reply := bytes.Clone(p)
	copy(reply[12:16], p[16:20])
	copy(reply[16:20], p[12:16])
	select {
	case r.queue <- reply:
		r.packets.Add(1)
	case <-r.done:
		return 0, io.EOF
	default:
	}
	return len(p), nil
}

type identity struct {
	cert, key []byte
	template  *x509.Certificate
	signer    *ecdsa.PrivateKey
}

func issue(name string, usage x509.ExtKeyUsage, ca *identity) (*identity, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	t := &x509.Certificate{
		SerialNumber: big.NewInt(int64(usage) + 1), Subject: pkix.Name{CommonName: name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(1, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature, BasicConstraintsValid: true,
	}
	parent, signer := t, key
	if ca == nil {
		t.IsCA = true
		t.KeyUsage |= x509.KeyUsageCertSign
	} else {
		parent, signer = ca.template, ca.signer
		t.ExtKeyUsage = []x509.ExtKeyUsage{usage}
	}
	der, err := x509.CreateCertificate(rand.Reader, t, parent, &key.PublicKey, signer)
	if err != nil {
		return nil, err
	}
	priv, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return nil, err
	}
	return &identity{pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: priv}), t, key}, nil
}

var mu sync.Mutex
var config openvpn.ServerConfig
var profile string
var server *openvpn.Server
var device *reflector

func configure() error {
	ca, err := issue("StikDebug Local CA", 0, nil)
	if err != nil {
		return err
	}
	host, err := issue("StikDebug", x509.ExtKeyUsageServerAuth, ca)
	if err != nil {
		return err
	}
	phone, err := issue("Phone", x509.ExtKeyUsageClientAuth, ca)
	if err != nil {
		return err
	}
	config = openvpn.ServerConfig{CA: ca.cert, Cert: host.cert, Key: host.key,
		ListenIP: "127.0.0.1", ListenPort: 51820, Pool: "10.7.0.0/24"}
	profile = fmt.Sprintf(`client
dev tun
proto udp
remote 127.0.0.1 51820
nobind
route-nopull
route 10.7.0.1 255.255.255.255
remote-cert-tls server
verify-x509-name StikDebug name
<ca>
%s</ca>
<cert>
%s</cert>
<key>
%s</key>
`, ca.cert, phone.cert, phone.key)
	return nil
}

//export StikStart
func StikStart() *C.char {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		return C.CString(profile)
	}
	if profile == "" {
		if err := configure(); err != nil {
			return C.CString(err.Error())
		}
	}
	device = &reflector{queue: make(chan []byte, 256), done: make(chan struct{})}
	config.Device = device
	s, err := openvpn.NewServer(config)
	if err != nil {
		return C.CString(err.Error())
	}
	if err = s.ListenAndServe(); err != nil {
		s.Close()
		return C.CString(err.Error())
	}
	server = s
	return C.CString(profile)
}

//export StikStop
func StikStop() {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		server.Close()
		server = nil
	}
}

//export StikStatus
func StikStatus() *C.char {
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return C.CString("Stopped")
	}
	sessions := server.OpenSessions()
	if len(sessions) == 0 {
		return C.CString("Listening on 127.0.0.1:51820")
	}
	return C.CString(fmt.Sprintf("Sessions: %d · Packets reflected: %d", len(sessions), device.packets.Load()))
}

//export StikCheck
func StikCheck() *C.char {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(10, 7, 0, 10)})
	if err != nil {
		return C.CString(err.Error())
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	peer := &net.UDPAddr{IP: net.IPv4(10, 7, 0, 1), Port: conn.LocalAddr().(*net.UDPAddr).Port}
	nonce := make([]byte, 32)
	rand.Read(nonce)
	if _, err = conn.WriteToUDP(nonce, peer); err != nil {
		return C.CString(err.Error())
	}
	reply := make([]byte, 64)
	n, from, err := conn.ReadFromUDP(reply)
	if err != nil {
		return C.CString(err.Error())
	}
	if !from.IP.Equal(peer.IP) || from.Port != peer.Port || !bytes.Equal(reply[:n], nonce) {
		return C.CString("Unexpected reply")
	}
	return C.CString("Verified round trip through 10.7.0.1")
}

func main() {}
