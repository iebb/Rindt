#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != "Linux" ]]; then
  echo "Build the Linux package on Linux with the same CPU architecture as the destination server." >&2
  exit 1
fi

JOCHEN_PYTHON="${JOCHEN_PYTHON:-python3}"
"$JOCHEN_PYTHON" scripts/embed-apns.py
"$JOCHEN_PYTHON" -m PyInstaller \
  --clean \
  --noconfirm \
  --onefile \
  --name jochen \
  --specpath build/pyinstaller \
  --workpath build/pyinstaller/work \
  --collect-all ntgcalls \
  --collect-all pytgcalls \
  --copy-metadata ntgcalls \
  --copy-metadata py-tgcalls \
  --hidden-import httpcore._async.http2 \
  --hidden-import h2 \
  --collect-data certifi \
  jochen.py
mkdir -p bin certs/apns
CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o bin/jochen-monitor ./cmd/monitor
./dist/jochen --help
./bin/jochen-monitor -h

echo "Built dist/jochen and bin/jochen-monitor. Keep config.toml, certs/ and .local/ next to the installed service configuration."
