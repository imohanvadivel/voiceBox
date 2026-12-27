#!/bin/bash
# Logic checks for the single-page workspace (task picker, model-load gating, progress, prompts).
# No service, models or microphone required.
set -euo pipefail
VOICEBOX_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VOICEBOX_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voicebox-workspace-check.XXXXXX")"
trap 'rm -rf "$VOICEBOX_TEST_DIR"' EXIT
export VOICEBOX_APP_SUPPORT="$VOICEBOX_TEST_DIR/support"
mkdir -p "$VOICEBOX_APP_SUPPORT"
source "$VOICEBOX_ROOT/scripts/toolchain.sh"
configure_sdk
VOICEBOX_SOURCES=()
while IFS= read -r source; do
    [[ "$source" == */VoiceBoxApp.swift ]] || VOICEBOX_SOURCES+=("$source")
done < <(find "$VOICEBOX_ROOT/Sources/VoiceBox" -name '*.swift')
VOICEBOX_FLAGS=()
VOICEBOX_PLUGINS="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
if [ -d "$VOICEBOX_PLUGINS" ]; then VOICEBOX_FLAGS+=(-plugin-path "$VOICEBOX_PLUGINS"); fi
swiftc -parse-as-library "${VOICEBOX_FLAGS[@]}" "${VOICEBOX_SOURCES[@]}" \
    "$VOICEBOX_ROOT/Tests/WorkspaceChecks.swift" -o "$VOICEBOX_TEST_DIR/workspace-check"
# The unbundled binary uses its own UserDefaults domain ("workspace-check"), not the app's.
"$VOICEBOX_TEST_DIR/workspace-check"
defaults delete workspace-check >/dev/null 2>&1 || true
