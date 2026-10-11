# Rindt

This repository contains the Rindt client and its companion Telegram/PSTN
bridge:

- `rinkx/` — Flutter client for iOS and Android.
- `justcall/` — Jochen's Python Telegram service, password-protected configuration UI,
  and Go ARCL/ContentDirect monitor.

Start with [the app README](rinkx/README.md) for client development and
[the bridge README](justcall/README.md) for service setup. Operational exports,
credentials, local sessions, build outputs, and protocol research captures are
excluded from version control. App-scoped APNs certificate distribution is
documented in [the push certificate guide](justcall/certs/apns/README.md).
