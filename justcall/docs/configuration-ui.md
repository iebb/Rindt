# Configuration web UI

The Jochen service includes a small password-protected configuration page.
It starts on `http://127.0.0.1:8080` by default, including when the Telegram or
call bridge settings are incomplete. The page shows the validation error while
the bridge remains stopped.

## First start

Copy `config.example.toml` to `config.toml` and start the service. When
`web.password` is missing or empty, Jochen generates a random password and
writes the complete configuration atomically with owner-only permissions:

```toml
[web]
enabled = true
host = "127.0.0.1"
port = 8080
password = "generated password"
```

Read the password directly from `config.toml`. It is intentionally not written
to the journal or HTTP access log.

## Settings

After signing in, the page can update:

- Which providers receive incoming-message notifications: Telegram bot,
  Telegram user, and Bark.
- Which providers receive incoming-call notifications: Telegram user and Bark.
- Whether unanswered calls are recorded and how long Jochen waits before
  answering for recording.
- Telegram bot credentials and allowed user IDs.
- Telegram user API credentials and target user ID.
- Bark server, device key, notification group, sound, urgency, and continuous
  call alert behavior.
- The web management password.

Runtime paths, the monitor program, account storage path, CA path, diagnostics,
and web bind details stay in `config.toml` and are not shown in the UI.

The interface opens in Simplified Chinese and uses regular font weight
throughout. The **账户** page lists only account names, numbers, and operational
state in compact cards with the saved Jochen avatar. It can merge or replace a
Rindt JSON export, rename an account inline, or remove an account after a
separate confirmation page. Chinese mobile numbers appear as `138 0000 0000`
without the `+86` prefix. HTTP tokens, SIP credentials, login tokens, and device
identifiers are never rendered.

The **短信** page reads the existing delivery database and shows up to 200 recent
messages. Messages can be filtered by account or searched by sender and content.
Both pages require the same authenticated session and CSRF-protected forms as
the settings page.

## Telegram user login

Save the Telegram API ID and API Hash first, then select **登录 Telegram 用户**.
Enter the Telegram phone number with its country prefix, submit the login code,
and enter the two-step verification password if Telegram requests it. The login
flow remains available even while the call bridge is stopped because no saved
Telegram session exists.

The phone number, login code, and two-step verification password are never
written to `config.toml` or application logs. A successful login atomically
replaces the saved Telegram session and reloads the bridge.

## Bark notifications

Copy the device key from the Bark iOS app into the **Bark** provider section.
The default server is `https://api.day.app`; a self-hosted Bark server can be
used by changing the server address. The device key is stored in the owner-only
`config.toml` and is never rendered back into the page or included in errors.

Bark can notify on incoming SMS, incoming calls, or both according to the
notification rules. Incoming-call alerts can optionally use Bark's 30-second
continuous ring mode. The test button uses
the values currently in the form without saving them. Runtime notifications go
through a bounded background queue, so a slow or unavailable Bark server cannot
delay Telegram event delivery or call signaling.

The Telegram API Hash is shown as a normal editable setting. Bot tokens, Bark
device keys, and the web password are never rendered back into the page.
Leaving a secret field blank preserves the current value. A save must pass the
same runtime validation as normal service startup. Successful saves replace
`config.toml` atomically, retain mode `0600`, and reload the call bridge without
restarting systemd.

Authentication sessions expire after 12 hours. The UI uses an HTTP-only,
same-site cookie, per-session form tokens, strict browser security headers, and
no remote scripts or styles.

## Remote access

The default address accepts local connections only. Forward it over SSH when
the service runs on another machine:

```bash
ssh -L 8080:127.0.0.1:8080 your-server
```

Then open `http://127.0.0.1:8080` locally. If the listen address is changed to a
LAN or public interface, put the service behind an HTTPS reverse proxy so the
configuration password and service credentials are encrypted in transit.

## SMS delivery and incoming-call deduplication

Telegram SMS delivery runs in a separate task. Slow or unavailable notification
services cannot block account status, call audio, or call signaling. Failed
messages remain in the event database and are retried periodically without a
service restart.

Delivery receipts are stored separately for each Telegram Bot recipient and
Telegram user target. Retries and restarts skip recipients with a recorded
success and retry only unconfirmed deliveries. Preserve the event database
(default: `.local/events.sqlite3`) when updating; the receipt table is created
automatically.

Incoming calls are deduplicated by account and call ID. A new call from the same
caller within 60 seconds is still handled normally when it has a new call ID.
