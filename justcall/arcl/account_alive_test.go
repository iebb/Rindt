package arcl

import (
	"context"
	"errors"
	"fmt"
	"net"
	"testing"
	"time"
)

func TestAccountAliveDisconnectRequiresFreshLogin(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	serverDone := make(chan error, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			serverDone <- err
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(time.Second))
		peer := &STCPConn{conn: conn, send: newSTCPRecordEncoder(42), receive: stcpStreamReader{reader: conn}}
		_, payload, err := peer.receive.ReadPayload()
		if err != nil {
			serverDone <- err
			return
		}
		call, err := parseSTCPServerCall(payload)
		if err != nil {
			serverDone <- err
			return
		}
		if call.command != CmdRegisterAlive {
			serverDone <- fmt.Errorf("unexpected command %s", call.command)
			return
		}
		ping := func() error {
			if err := peer.writePayload(stcpDataPing, nil); err != nil {
				return err
			}
			kind, body, err := peer.receive.ReadPayload()
			if err != nil {
				return err
			}
			if kind != stcpDataPong || len(body) != 0 {
				return fmt.Errorf("STCP ping response type=%d bytes=%d", kind, len(body))
			}
			return nil
		}
		// The transport can ping before an RPC completes and while idle.
		if err := ping(); err != nil {
			serverDone <- err
			return
		}
		if err = peer.writeRPCResponse(call.callID, 0, EncodeAccountAliveNotificationResponse()); err != nil {
			serverDone <- err
			return
		}
		if err := ping(); err != nil {
			serverDone <- err
			return
		}
		if err := peer.writePayload(stcpDataPong, nil); err != nil {
			serverDone <- err
			return
		}
		id, err := peer.WriteRPC(CmdNotifyDisconnect, "AccountAlive", nil)
		if err != nil {
			serverDone <- err
			return
		}
		_, err = peer.ReadRPC(id, time.Second)
		serverDone <- err
	}()
	client := NewAccountAliveClient("synthetic-ca-path")
	client.Endpoints = []string{listener.Addr().String()}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	err = client.Run(ctx, "synthetic-session", "synthetic-token", "synthetic-account")
	if !errors.Is(err, ErrAccountAliveDisconnected) {
		t.Fatalf("invalidated account kept reconnecting with stale session: %v", err)
	}
	if client.Endpoint() != "" {
		t.Fatal("invalidated account still marked registered")
	}
	if err := <-serverDone; err != nil {
		t.Fatalf("disconnect notification was not acknowledged: %v", err)
	}
}

func TestDeadSocketWriteHasDeadline(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	err := writeWithDeadline(client, []byte("keepalive"), 10*time.Millisecond)
	var networkError net.Error
	if !errors.As(err, &networkError) || !networkError.Timeout() {
		t.Fatalf("blocked write did not time out: %v", err)
	}
}
