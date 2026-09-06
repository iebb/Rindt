# justcall

Monitors every account in a Rinkx/JustCall account export concurrently and forwards events to one Telegram user account.

- Incoming SMS messages are sent as Telegram messages.
- Incoming calls ring `target_user_id` through a private PyTgCalls call and bridge the caller audio when answered.
- If Telegram is not answered within `record_after_seconds` (20 by default), the source call is answered, recorded, and sent to Telegram.
- Telegram authorization is stored in `.local/telegram.session` and is never committed.

## Configuration

Copy `config.example.toml` to `config.toml` and set:

```toml
[telegram]
api_key = "your Telegram app hash"
api_id = 123456
target_user_id = 123456789
session = ".local/telegram"

[justcall]
accounts = ".local/accounts.json"
monitor = "bin/justcall-monitor"
ca = "certs/juphoon-ca.pem"
record_after_seconds = 20
```

`target_user_id` must identify a different Telegram user who can receive calls from the authenticated Telegram account.

## Install

Linux x86-64 and Python 3.11 or newer are required.

```bash
python3 -m venv .venv
.venv/bin/pip install .
mkdir -p bin .local
go build -o bin/justcall-monitor ./cmd/monitor
cp config.example.toml config.toml
chmod 600 config.toml .local/accounts.json
.venv/bin/justcall --config config.toml login
sudo .venv/bin/justcall --config config.toml install
```

The `login` command prompts for the Telegram phone, login code, and two-factor password when required, then saves the session under `.local/`.

## Service Commands

```bash
sudo .venv/bin/justcall --config config.toml install
.venv/bin/justcall --config config.toml status
sudo .venv/bin/justcall --config config.toml uninstall
```

Inspect logs with:

```bash
journalctl -u justcall -f
```

## Call diagnostics

Set `JUSTCALL_VERBOSE=1` in the service environment for swap RPC IDs,
reliable sequence/acknowledgement state, and request timing. Call progress
and Telegram playback/microphone frame counts are logged without raw audio
or credentials. Do not enable the older raw `ARCL_TRACE` for the daemon.

For a read-only idle-session check, run the monitor with `-probe-after 10s`
or set `JUSTCALL_PROBE_AFTER=10s` for the Python daemon. This queues
`getRelations.User.User` ten seconds after each account becomes ready;
it does not place a phone or Telegram call.

See [Call bridge architecture](docs/call-bridge.md) for the signaling, media,
keepalive, hangup, and verification flow.
