package arcl

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

type interruptedRead struct {
	data []byte
	err  error
}

func TestDialTLSContextCancelsRouterHello(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), DNSNames: []string{RouterCertificateName},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true, IsCA: true,
	}
	certificate, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	caPath := filepath.Join(t.TempDir(), "router-ca.pem")
	if err := os.WriteFile(caPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certificate}), 0600); err != nil {
		t.Fatal(err)
	}
	listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{{Certificate: [][]byte{certificate}, PrivateKey: key}},
		MinVersion:   tls.VersionTLS12,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	connected := make(chan error, 1)
	closed := make(chan error, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			connected <- err
			return
		}
		defer conn.Close()
		connected <- conn.(*tls.Conn).Handshake()
		// Hold the protocol hello open after a successful TLS handshake.
		var buffer [1]byte
		_, err = conn.Read(buffer[:])
		closed <- err
	}()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	result := make(chan error, 1)
	go func() {
		conn, err := DialTLSContext(ctx, listener.Addr().String(), caPath, 8*time.Second)
		if conn != nil {
			conn.Close()
		}
		result <- err
	}()
	select {
	case err := <-connected:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("fixture TLS handshake timed out")
	}
	cancel()
	select {
	case err := <-result:
		if err == nil {
			t.Fatal("cancelled media dial unexpectedly succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("cancellation waited for the eight-second Router hello timeout")
	}
	select {
	case err := <-closed:
		if err == nil {
			t.Fatal("client remained connected after cancellation")
		}
	case <-time.After(time.Second):
		t.Fatal("cancelled Router connection was not closed")
	}
}

type interruptedReader struct{ reads []interruptedRead }

func (r *interruptedReader) Read(target []byte) (int, error) {
	if len(r.reads) == 0 {
		return 0, io.EOF
	}
	next := &r.reads[0]
	n := copy(target, next.data)
	next.data = next.data[n:]
	if len(next.data) != 0 {
		return n, nil
	}
	err := next.err
	r.reads = r.reads[1:]
	return n, err
}

func TestRouterFrameSurvivesHeaderAndBodyTimeouts(t *testing.T) {
	first := PrefixLength([]byte("first audio frame"))
	second := PrefixLength([]byte("second audio frame"))
	reader := &interruptedReader{reads: []interruptedRead{
		{data: first[:2], err: os.ErrDeadlineExceeded},
		{data: first[2:4]},
		{data: first[4:9], err: os.ErrDeadlineExceeded},
		{data: first[9:]},
		{data: second},
	}}
	conn := &TLSConn{}
	for range 2 {
		if _, err := conn.readFrameFrom(reader); !os.IsTimeout(err) {
			t.Fatalf("expected interrupted poll: %v", err)
		}
	}
	for _, want := range [][]byte{[]byte("first audio frame"), []byte("second audio frame")} {
		got, err := conn.readFrameFrom(reader)
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("frame=%q want=%q err=%v", got, want, err)
		}
	}
}
