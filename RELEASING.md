# Releases

The `Release Rindt and Jochen` GitHub Actions workflow publishes one release
containing:

- `rindt-<version>-arm64-v8a.apk`, signed for Android package `pm.sox.rin`.
- `jochen-<version>-linux-x64.tar.gz`, with native x64 Jochen and monitor
  executables.
- `jochen-<version>-linux-arm64.tar.gz`, with native arm64 Jochen and monitor
  executables.
- A SHA-256 file beside each artifact.

Push a `v*` tag or run the workflow manually with a release tag. The workflow
uses Flutter 3.44.2 and builds each Jochen archive on a native Linux runner.

Android signing uses the repository secrets `ANDROID_KEYSTORE_BASE64`,
`ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`, and `ANDROID_STORE_PASSWORD`. Keep
an offline backup of the corresponding keystore; later builds of
`pm.sox.rin` must use the same key to update an installed copy.
