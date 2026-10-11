package main

import (
	"errors"

	"github.com/iebb/justcall/arcl"
)

func connectionAttemptEvent(index int, reconnecting bool) monitorEvent {
	state := "connecting"
	if reconnecting {
		state = "reconnecting"
	}
	return monitorEvent{Type: "status", AccountIndex: index, State: state}
}

func connectionFailureEvent(index int, err error) monitorEvent {
	return monitorEvent{
		Type: "status", AccountIndex: index, State: "failed",
		ErrorCode: "connection_failed", Error: publicError(err),
	}
}

// Authentication is independent of Router connectivity. Reporting an HTTP
// refresh result lets an active call finish, but an explicit expiry blocks
// subsequent account logins until the user supplies credentials or resumes.
// Only the cloud client's explicit expired-authentication error proves that
// interactive login is needed; socket and RPC failures do not.
func authenticationEvent(index int, err error) monitorEvent {
	event := monitorEvent{Type: "auth", AccountIndex: index, State: "valid"}
	if err == nil {
		return event
	}
	event.State = "unknown"
	event.Error = publicError(err)
	if errors.Is(err, arcl.ErrCloudAuthenticationExpired) {
		event.State = "expired"
		event.ErrorCode = "authentication_expired"
	}
	return event
}
