#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
for MODE in release debug; do
  BIN="$DIR/build/linux/x64/$MODE/bundle/hyperconnect_flutter"
  if [[ -x "$BIN" ]]; then
    echo "Starting $BIN"
    exec "$BIN" "$@"
  fi
done
echo "未找到已构建的界面程序，请先构建：" >&2
echo "  distrobox enter hc-build -- bash -lc 'cd $DIR && flutter build linux --release'" >&2
exit 1
