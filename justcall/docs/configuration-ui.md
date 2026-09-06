# Configuration web UI

The JustCall service includes a small password-protected configuration page.
It starts on `http://127.0.0.1:8080` by default, including when the Telegram or
call bridge settings are incomplete. The page shows the validation error while
the bridge remains stopped.

## First start

Copy `config.example.toml` to `config.toml` and start the service. When
`web.password` is missing or empty, JustCall generates a random password and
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

- Telegram API ID, API hash, bot token, target user, allowed bot users, and
  session path.
- Account export, monitor binary, Router CA, unanswered-call delay, and verbose
  diagnostics.
- Web listen address, port, and password.

The interface opens in Simplified Chinese and uses regular font weight
throughout. The **账户** page lists only account names, numbers, and operational
state. It can merge or replace a Rinkx JSON export, rename an account, or remove
an account. HTTP tokens, SIP credentials, login tokens, and device identifiers
are never rendered.

The **短信** page reads the existing delivery database and shows up to 200 recent
messages. Messages can be filtered by account or searched by sender and content.
Both pages require the same authenticated session and CSRF-protected forms as
the settings page.

Stored API hashes, bot tokens, and the web password are never rendered back
into the page. Leaving a secret field blank preserves the current value. A save
must pass the same runtime validation as normal service startup. Successful
saves replace `config.toml` atomically, retain mode `0600`, and reload the call
bridge without restarting systemd.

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
