# Account keepalive and recovery

The 2026-10-01 outage left `jochen.service` running while all four Router logins
failed with status `393216`. HTTP authentication renewal was still succeeding,
but Router phone-login credentials had only been fetched at process startup on
2026-09-15. Reconnects reused those cached credentials indefinitely. Refreshing
credentials during the service restart restored all four accounts.

Live heartbeat validation also exposed a separate notification-connection bug:
the server sends STCP transport pings (type `2`), which the old reader rejected
as an unsupported data type. This closed each registered AccountAlive connection
after roughly one second and caused continuous endpoint cycling. The native
ARM64 SDK's `StreamConnectionI` dispatcher at `0xdda57c` routes type `2` to
`0xdda7e4`, which sends an empty type `0x0e` pong. Jochen now handles these
transport controls both while waiting for RPC responses and while idle,
preserving the stream cipher state. Received pongs require no reply.

The monitor now fetches a new Router credential before reconnecting. Requests
are limited to one refresh per account per 30 seconds during outages. A temporary
cloud failure preserves the cached credential and retries automatically; it does
not log or write credentials. Daily HTTP authentication renewal remains enabled.

Each connected account sends a read-only `getRelations.User.User` heartbeat
every 30 seconds and requires a successful response within 15 seconds. The
heartbeat runs asynchronously through the normal signaling queue, including
during calls. Missing or rejected responses close that account's connection and
start its reconnect loop with refreshed credentials. There is only one pending
heartbeat per account. An acknowledged heartbeat refreshes the reported online
state and writes `account N: keepalive ok` with latency and AccountAlive status.

AccountAlive continues handling the provider's checks and reconnecting across
its endpoints. Startup allows a complete endpoint cycle instead of cancelling
after the first timed-out dial. Connection failures and recovery transitions
are logged without credentials. A server `notifyDisconnect` is acknowledged and now invalidates
the enclosing account session immediately. AccountAlive remaining unregistered
for the heartbeat timeout also triggers a full login. Transport writes have an
8-second deadline, so an unresponsive socket cannot block recovery indefinitely.
The existing three-second Router transport and secondary-route keepalives remain.

These account/transport heartbeats do not renew an active phone call. CallEx
also requires its own 30-second renewal, matching the interval advertised in
create/accept. See [Call session renewal](call-keepalive.md) for the native
protocol evidence, acknowledged renewal logs, and long-call verification.

Configure timing in `config.toml` (both values must be positive seconds):

```toml
[jochen]
keepalive_interval_seconds = 30
keepalive_timeout_seconds = 15
```

The standalone monitor accepts `-keepalive-interval 30s` and
`-keepalive-timeout 15s`. Web configuration saves preserve these settings.
With the web UI enabled, an unexpected bridge/monitor exit is retried after five
seconds without requiring a configuration save. Invalid configuration still
waits for correction. A monitor that ignores termination is killed after five
seconds before a replacement starts, preventing duplicate account sessions.

Deployment verification requires four `monitoring` events followed by repeated
successful heartbeats for each account. A running systemd process alone is not
proof of account availability. Logs contain state, timing and response codes;
do not enable legacy `ARCL_TRACE`, which may include packet contents.
