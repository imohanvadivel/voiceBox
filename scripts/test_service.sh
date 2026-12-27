#!/bin/bash
# Exercise Swift service ownership with real Python processes and a fake login registrar.
# All runtime files are temporary; this never registers an actual macOS login item.
set -euo pipefail
VOICEBOX_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VOICEBOX_TEST_PYTHON="${VOICEBOX_TEST_PYTHON:-$VOICEBOX_ROOT/.venv-dev/bin/python}"
if [ ! -x "$VOICEBOX_TEST_PYTHON" ]; then
    VOICEBOX_TEST_PYTHON="$HOME/Library/Application Support/VoiceBox/venv/bin/python"
fi
[ -x "$VOICEBOX_TEST_PYTHON" ] || { echo 'Create a Python environment with make dev-env first.' >&2; exit 1; }
export VOICEBOX_TEST_PYTHON

VOICEBOX_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voicebox-service-check.XXXXXX")"
trap 'rm -rf "$VOICEBOX_TEST_DIR"' EXIT
export VOICEBOX_APP_SUPPORT="$VOICEBOX_TEST_DIR/support"
export VOICEBOX_BACKEND_DIR="$VOICEBOX_ROOT/backend"
export PYTHONPATH="$VOICEBOX_ROOT/backend"
export HF_HOME="$VOICEBOX_APP_SUPPORT/hf-cache"
export HF_HUB_OFFLINE=1 VOICEBOX_DEVICE=cpu

source "$VOICEBOX_ROOT/scripts/toolchain.sh"
configure_sdk
swiftc -parse-as-library \
    "$VOICEBOX_ROOT/Sources/VoiceBox/Core/BackendManager.swift" \
    "$VOICEBOX_ROOT/Sources/VoiceBox/Core/LoginService.swift" \
    "$VOICEBOX_ROOT/Sources/VoiceBox/Core/Settings.swift" \
    "$VOICEBOX_ROOT/Sources/VoiceBox/Core/APIClient.swift" \
    "$VOICEBOX_ROOT/Sources/VoiceBox/Core/APIModels.swift" \
    "$VOICEBOX_ROOT/Tests/ServiceLifecycleChecks.swift" \
    -o "$VOICEBOX_TEST_DIR/service-check"
"$VOICEBOX_TEST_DIR/service-check"
