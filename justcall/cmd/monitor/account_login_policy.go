package main

import (
	"errors"

	"github.com/iebb/justcall/arcl"
)

// These are explicit provider decisions, not transport failures. A reconnect
// after either one can take the session back from the official application.
func terminalAccountLoginCode(err error) string {
	switch {
	case errors.Is(err, arcl.ErrAccountAliveDisconnected):
		return "session_replaced"
	case errors.Is(err, arcl.ErrCloudAuthenticationExpired):
		return "authentication_expired"
	default:
		return ""
	}
}
