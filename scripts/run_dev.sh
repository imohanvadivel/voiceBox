#!/bin/bash
# Build (debug) and run VoiceBox against the in-repo backend sources.
#
# Usage: scripts/run_dev.sh [extra args passed to the app]
#
# Env:
#   VOICEBOX_BACKEND_DIR   backend source dir (default: <repo>/backend)
#   The app always uses ~/Library/Application Support/VoiceBox for venv, hf-cache and history.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=scripts/toolchain.sh
source "$ROOT/scripts/toolchain.sh"
configure_sdk

cd "$ROOT"
swift build
BIN="$(swift build --show-bin-path)/VoiceBox"

export VOICEBOX_BACKEND_DIR="${VOICEBOX_BACKEND_DIR:-$ROOT/backend}"
echo "==> Running $BIN"
echo "    VOICEBOX_BACKEND_DIR=$VOICEBOX_BACKEND_DIR"
exec "$BIN" "$@"
