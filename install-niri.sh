#!/usr/bin/env bash
set -euo pipefail

SRC="$(dirname "$(readlink -f "$0")")/target/release/niri"
DEST="/usr/bin/niri"

if [[ ! -x "$SRC" ]]; then
    echo "error: $SRC not found or not executable. Build it first with 'cargo build --release'." >&2
    exit 1
fi

sudo rm -f "$DEST"
sudo cp "$SRC" "$DEST"

echo "Installed $SRC -> $DEST"
