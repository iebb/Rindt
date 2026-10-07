#!/bin/sh
set -eu
# Xcode does not inherit a login shell's Homebrew PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v go >/dev/null || { echo 'error: Install Go 1.26 or newer (brew install go) to build the direct voice engine.'; exit 1; }
VOICE_ROOT="$(CDPATH= cd -- "$SRCROOT/../../justcall" && pwd)"
VOICE_OUTPUT="$BUILT_PRODUCTS_DIR/libRindtVoice.a"
VOICE_TEMP="$DERIVED_FILE_DIR/rindt-voice"
mkdir -p "$VOICE_TEMP"
VOICE_LIBS=""
for VOICE_ARCH in $ARCHS; do
  case "$VOICE_ARCH" in arm64) VOICE_GOARCH=arm64 ;; x86_64) VOICE_GOARCH=amd64 ;; *) echo "error: Unsupported iOS architecture $VOICE_ARCH"; exit 1 ;; esac
  case "$PLATFORM_NAME" in
    iphonesimulator) VOICE_TARGET="$VOICE_ARCH-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}-simulator" ;;
    iphoneos) VOICE_TARGET="$VOICE_ARCH-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}" ;;
    *) echo "error: Unsupported platform $PLATFORM_NAME"; exit 1 ;;
  esac
  VOICE_SDK="$(xcrun --sdk "$PLATFORM_NAME" --show-sdk-path)"
  VOICE_CC="$(xcrun --sdk "$PLATFORM_NAME" --find clang)"
  (cd "$VOICE_ROOT" && CGO_ENABLED=1 GOOS=ios GOARCH="$VOICE_GOARCH" CC="$VOICE_CC" CGO_CFLAGS="-target $VOICE_TARGET -isysroot $VOICE_SDK" CGO_LDFLAGS="-target $VOICE_TARGET -isysroot $VOICE_SDK" go build -trimpath -buildmode=c-archive -o "$VOICE_TEMP/libRindtVoice-$VOICE_ARCH.a" ./cmd/monitor)
  VOICE_LIBS="$VOICE_LIBS $VOICE_TEMP/libRindtVoice-$VOICE_ARCH.a"
done
# ARCHS and derived paths come from Xcode; preserve spaces in the final path.
if [ "$ARCHS" = arm64 ] || [ "$ARCHS" = x86_64 ]; then
  cp "$VOICE_TEMP/libRindtVoice-$ARCHS.a" "$VOICE_OUTPUT"
else
  xcrun lipo -create "$VOICE_TEMP/libRindtVoice-arm64.a" "$VOICE_TEMP/libRindtVoice-x86_64.a" -output "$VOICE_OUTPUT"
fi
