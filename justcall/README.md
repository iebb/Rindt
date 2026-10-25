# Jochen

Monitors every account in a Rindt account export concurrently and routes events to configured notification providers.

- Incoming SMS messages can notify a Telegram bot, a Telegram user, and Bark independently.
- Incoming calls can ring `target_user_id` through a private PyTgCalls call and can send a Bark alert.
- Optional unanswered-call recording starts after the configured delay and sends the recording to Telegram.
- Telegram authorization is stored in `.local/telegram.session` and is never committed.
- Optional Bark notifications can deliver incoming SMS and call alerts without delaying Telegram handling.

## Configuration

Copy `config.example.toml` to `config.toml` and set:

```toml
[telegram]
api_key = "your Telegram app hash"
api_id = 123456
bot_token = "your Telegram bot token"
target_user_id = 123456789
session = ".local/telegram"

[jochen]
accounts = ".local/accounts.json"
monitor = "bin/jochen-monitor"
ca = "certs/juphoon-ca.pem"
verbose = false
keepalive_interval_seconds = 30
keepalive_timeout_seconds = 15

[web]
enabled = true
host = "127.0.0.1"
port = 8080
password = ""

[bark]
server_url = "https://api.day.app"
device_key = ""
group = "Jochen"
sound = ""
level = "active"
continuous_call = false

[notifications]
message_telegram_bot = true
message_telegram_user = false
message_bark = false
call_telegram_user = true
call_bark = false
record_unanswered = true
record_after_seconds = 20
```

`target_user_id` must identify a different Telegram user who can receive calls from the authenticated Telegram account.

The first config load replaces an empty or missing `web.password` with a strong
random password and writes it to `config.toml` with mode `0600`. The password is
never printed in logs. Read it from the `[web]` section, then open
`http://127.0.0.1:8080`. The page configures notification rules and providers;
a valid save reloads the bridge automatically.
The Chinese interface also includes account import, rename, and removal, plus a
searchable viewer for received messages. Account numbers use local formatting
without displaying the `+86` prefix, and account credentials remain hidden.
Telegram user authorization can be completed inside the web UI with a phone
number, login code, and two-step verification password when required.
The Bark section accepts the device key copied from the Bark app, supports the
official service or a self-hosted server, and can send a test notification
before saving. Bark failures are logged without the device key and do not block
Telegram or the call bridge.

For a remote server, keep the default loopback address and use an SSH tunnel:

```bash
ssh -L 8080:127.0.0.1:8080 your-server
```

See [Configuration web UI](docs/configuration-ui.md) for first-time setup,
password behavior, and remote access.
See [Account keepalive and recovery](docs/account-keepalive.md) for heartbeat
timing, automatic reconnects, and account health verification.
See [Call session renewal](docs/call-keepalive.md) for the separate 30-second
CallEx timer, original-client protocol evidence, and 90-second disconnect checks.

## iOS push

Enable iOS access in the web UI. In Rindt, enter your server's HTTPS address and
tap “Get device key”. The phone saves a separate random key for that server in
Keychain. Paste it into the web UI's iOS page, select the numbers to link, then
connect in the app. The server stores only its hash; an unlinked key cannot read
accounts or messages. Each key is bound to its device, including WebSocket and
account-session requests. Revoke a phone from the web UI without changing other
phones' keys. The optional `mobile.api_token` setting remains for old clients;
leave it empty for new deployments.

Keep the admin UI on loopback when exposing the mobile API through HTTPS. See
[Apache mobile gateway](deploy/apache-mobile.conf.example) for an example that
exposes `/api/mobile/` and `/healthz` while keeping the admin UI behind SSH.

The TestFlight app uses `eu.badasstemple.juice`. Its intentionally public,
app-scoped APNs TLS identity is embedded in the server executable, allowing SMS
notifications and VoIP call pushes directly to Apple without an external key
file. The repository and release archive also provide `certs/apns/juice.pem`.
Enable push in the web UI’s iOS settings. An empty `certificate_path` uses the
embedded identity; an explicit path overrides it and must be valid.
See [certificate setup, renewal and custom apps](certs/apns/README.md). Existing
`.p8` configurations remain supported.

## Install

Linux x86-64 or arm64 and Python 3.11 or newer are required when installing
from source. Ready-to-run archives are available from GitHub Releases.

```bash
python3 -m venv .venv
.venv/bin/pip install .
mkdir -p bin .local
go build -o bin/jochen-monitor ./cmd/monitor
cp config.example.toml config.toml
chmod 600 config.toml .local/accounts.json
.venv/bin/jochen --config config.toml login
sudo .venv/bin/jochen --config config.toml install
```

The `login` command prompts for the Telegram phone, login code, and two-factor password when required, then saves the session under `.local/`.

## Service Commands

```bash
sudo .venv/bin/jochen --config config.toml install
.venv/bin/jochen --config config.toml status
sudo .venv/bin/jochen --config config.toml uninstall
```

Inspect logs with:

```bash
journalctl -u jochen -f
```

## Call diagnostics

Set `verbose = true` under `[jochen]`, or set `JOCHEN_VERBOSE=1` in the
service environment for swap
RPC IDs, reliable sequence/acknowledgement state, and request timing. Call
progress and Telegram playback/microphone frame counts are logged without raw
audio or credentials. Do not enable the older raw `ARCL_TRACE` for the daemon.

For a read-only idle-session check, run the monitor with `-probe-after 10s`
or set `JOCHEN_PROBE_AFTER=10s` for the Python daemon. This queues
`getRelations.User.User` ten seconds after each account becomes ready;
it does not place a phone or Telegram call.

See [Call bridge architecture](docs/call-bridge.md) for the signaling, media,
keepalive, hangup, and verification flow.
