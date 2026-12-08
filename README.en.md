# Rindt

[中文](README.md)

Rindt is an unofficial iOS and Android client for China Mobile 无忧行 (JegoTrip) numbers. Jochen is its self-hosted companion server: it stays online for those numbers and forwards SMS and incoming calls to Telegram, Bark, or an iPhone.

This project is not affiliated with China Mobile, 无忧行, or Juphoon. The apps and the detailed guides are in Simplified Chinese.

## Features

Rindt app:

- Multiple numbers with separate inboxes and call history
- Internet calling with mute, speaker, keypad, and call recording
- Number hosting (号码托管), which delivers a number's calls and SMS to the phone
- On iOS with Jochen, incoming calls ring through CallKit and new SMS arrive as notifications, even while the app is not running

Jochen server:

- Monitors several numbers at once and reconnects automatically
- SMS notifications through a Telegram bot, a Telegram user account, Bark, and iOS push
- Incoming calls bridged to a private Telegram call or rung on an iPhone, configurable per number
- Voicemail recording for unanswered calls, delivered by the Telegram bot
- Password-protected web admin for rules, accounts, messages, iPhone pairing, and Telegram login
- A built-in, intentionally public APNs identity for the Rindt TestFlight app, so self-hosted servers push directly to Apple without a developer account

## Getting started

| Goal | Guide |
| --- | --- |
| Use a number on Android | [docs/android.md](docs/android.md) |
| Receive calls and SMS on an iPhone in the background | [docs/ios.md](docs/ios.md) |
| Forward SMS and calls to Telegram or Bark | [justcall/README.md](justcall/README.md) |

Android APKs (arm64-v8a) and Jochen Linux builds (x64 and arm64) are available on [GitHub Releases](https://github.com/iebb/Rindt/releases). Release v1.0.1 predates iOS pairing. Build Jochen from `master` for iOS push.

To install Rindt on an iPhone, install TestFlight and open the invitation. Apple's page lists the beta as “juice.”. [Join the iOS beta](https://testflight.apple.com/join/cdtZvpQr)

## Repository

| Directory | Contents |
| --- | --- |
| `rinkx/` | Flutter client with native iOS (CallKit, PushKit) and Android voice bridges |
| `justcall/` | Jochen: Python service (web admin, Telegram, push) and Go monitor |
| `docs/` | User guides |

```sh
# Jochen
cd justcall
python3 -m venv .venv && .venv/bin/pip install . pytest
.venv/bin/python -m pytest -q
go test -race ./... && go vet ./...

# Rindt
cd rinkx
flutter pub get && flutter gen-l10n
flutter analyze && flutter test
```

Technical notes in English: [call bridge](justcall/docs/call-bridge.md), [call session renewal](justcall/docs/call-keepalive.md), and [account keepalive](justcall/docs/account-keepalive.md).

## License

The Rindt and Jochen project source is available under the GNU Affero General Public License v3.0 (`AGPL-3.0-only`). Third-party components are subject to their own terms. [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
