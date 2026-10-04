package main

import (
	"bytes"
	"os"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

type fakeHealthRouter struct {
	t        *testing.T
	requests int
	response []byte
}

func (router *fakeHealthRouter) WriteRPC(command, oid string, args []byte) (uint32, error) {
	if command != "clientResolveHosts.RouterClient.Common" || oid != "Router" || !bytes.Equal(args, arcl.EncodeResolveHosts("AccountEntry")) {
		router.t.Fatal("media health probe changed the established Router protocol")
	}
	router.requests++
	return uint32(router.requests), nil
}

func (router *fakeHealthRouter) ReadRPC(id uint32, timeout time.Duration) ([]byte, error) {
	if id != uint32(router.requests) || timeout > time.Millisecond {
		router.t.Fatal("health polling lost its request ID or blocked the audio loop")
	}
	if router.response == nil {
		return nil, os.ErrDeadlineExceeded
	}
	return router.response, nil
}

func TestMobileRouterHealthPollsWithoutBlockingAudio(t *testing.T) {
	now := time.Now()
	health := mobileRouterHealth{lastProbe: now}
	router := &fakeHealthRouter{t: t}
	if err := health.poll(router, now.Add(2*time.Second)); err != nil || router.requests != 0 {
		t.Fatal("idle probe fired before the existing three-second interval")
	}
	if err := health.poll(router, now.Add(3*time.Second)); err != nil || router.requests != 1 || !health.waiting {
		t.Fatal("probe did not retain a pending reply across audio ticks")
	}
	if err := health.poll(router, now.Add(3200*time.Millisecond)); err != nil || router.requests != 1 {
		t.Fatal("pending probe was duplicated")
	}
	// Successful empty host list: version, bool, count, reserved word.
	router.response = []byte{0, 1, 0, 0, 0, 0, 0, 0, 0, 0}
	if err := health.poll(router, now.Add(3300*time.Millisecond)); err != nil || health.waiting {
		t.Fatal("valid probe reply was not consumed")
	}
	router.response = nil
	if err := health.poll(router, now.Add(6300*time.Millisecond)); err != nil || router.requests != 2 {
		t.Fatal("probe was not scheduled again after the existing interval")
	}
	if err := health.poll(router, now.Add(7300*time.Millisecond)); err == nil {
		t.Fatal("missing health reply outlived the existing one-second limit")
	}
}
