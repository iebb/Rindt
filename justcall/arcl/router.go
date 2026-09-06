package arcl

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

const RouterCertificateName = "cloud.juphoon.com"

var DefaultRouterEndpoints = []string{
	"awstlsa.jegotrip.com.cn:10900",
	"awstlsb.jegotrip.com.cn:10900",
}

type ProbeResult struct {
	Endpoint        string
	TLSVersion      uint16
	CipherSuite     uint16
	LeafFingerprint string
	LeafSubject     string
}

func ProbeTLS(ctx context.Context, endpoint, caPath string) (ProbeResult, error) {
	pem, err := os.ReadFile(caPath)
	if err != nil {
		return ProbeResult{}, fmt.Errorf("read Router CA: %w", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return ProbeResult{}, errors.New("Router CA file contains no certificates")
	}
	dialer := &tls.Dialer{
		NetDialer: &net.Dialer{Timeout: 10 * time.Second},
		Config: &tls.Config{
			MinVersion: tls.VersionTLS12,
			MaxVersion: tls.VersionTLS12,
			RootCAs:    roots,
			ServerName: RouterCertificateName,
		},
	}
	connection, err := dialer.DialContext(ctx, "tcp", endpoint)
	if err != nil {
		return ProbeResult{}, fmt.Errorf("Router TLS handshake: %w", err)
	}
	defer connection.Close()
	state := connection.(*tls.Conn).ConnectionState()
	if len(state.PeerCertificates) == 0 {
		return ProbeResult{}, errors.New("Router supplied no peer certificate")
	}
	leaf := state.PeerCertificates[0]
	fingerprint := sha256.Sum256(leaf.Raw)
	return ProbeResult{
		Endpoint:        endpoint,
		TLSVersion:      state.Version,
		CipherSuite:     state.CipherSuite,
		LeafFingerprint: strings.ToUpper(hex.EncodeToString(fingerprint[:])),
		LeafSubject:     leaf.Subject.String(),
	}, nil
}
