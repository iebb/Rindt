# Rindt

Flutter client for call forwarding, inbox, and Justalk voice (Router TLS, not SIP REGISTER).

The Android voice bridge is ARM64-only and uses the exact proprietary `libmtc.so`
and `libzmf.so` binaries from the corresponding official Android release. The
bridge exposes only Router login, TLS pinning, SipGateway registration, and
session lifecycle to Flutter.

The iOS app never attempts automatic carrier verification or changes cellular
settings. When number parking is enabled, it tells the user how to turn on Data
Roaming in iOS Settings and waits for explicit confirmation before continuing.
See [iOS data roaming](docs/ios-data-roaming.md).

The iOS build uses Nekoko LLC’s `eu.badasstemple.juice` and is distributed
through TestFlight. See [iOS TestFlight, device pairing and the 3D orange icon](docs/testflight.md).

## Development

```bash
flutter gen-l10n
flutter analyze
flutter test
```

The companion Telegram/PSTN bridge is maintained in the repository's
`justcall/` directory.
