#!/bin/bash
# Weak-reference lifecycle checks and waveform peak-RSS regression; no models or microphone access.
set -euo pipefail
VOICEBOX_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VOICEBOX_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voicebox-memory-check.XXXXXX")"
trap 'rm -rf "$VOICEBOX_TEST_DIR"' EXIT
export VOICEBOX_APP_SUPPORT="$VOICEBOX_TEST_DIR/support"
mkdir -p "$VOICEBOX_APP_SUPPORT"
source "$VOICEBOX_ROOT/scripts/toolchain.sh"
configure_sdk
VOICEBOX_SOURCES=()
# Snapshot the components under test; unrelated UI edits must not race compilation.
mkdir -p "$VOICEBOX_TEST_DIR/sources"
while IFS= read -r source; do
    cp "$source" "$VOICEBOX_TEST_DIR/sources/$(basename "$source")"
done < <(find "$VOICEBOX_ROOT/Sources/VoiceBox/Core" -name '*.swift')
for source in App/AppState.swift Design/Theme.swift Design/Components.swift Design/Styles.swift Features/Speak/SpeakSession.swift \
    Features/Speak/SpeakSamples.swift Features/Speak/SpeechTextEditor.swift Features/Speak/ModelParameters.swift \
    Features/Models/ModelCatalogBrowser.swift Features/Transcribe/TranscribeSession.swift \
    Features/Transcribe/TranscribeAudioConverter.swift; do
    cp "$VOICEBOX_ROOT/Sources/VoiceBox/$source" "$VOICEBOX_TEST_DIR/sources/$(basename "$source")"
done
while IFS= read -r source; do VOICEBOX_SOURCES+=("$source"); done \
    < <(find "$VOICEBOX_TEST_DIR/sources" -name '*.swift')
VOICEBOX_FLAGS=()
VOICEBOX_PLUGINS="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
if [ -d "$VOICEBOX_PLUGINS" ]; then VOICEBOX_FLAGS+=(-plugin-path "$VOICEBOX_PLUGINS"); fi
swiftc -O -parse-as-library "${VOICEBOX_FLAGS[@]}" "${VOICEBOX_SOURCES[@]}" \
    "$VOICEBOX_ROOT/Tests/MemoryChecks.swift" -o "$VOICEBOX_TEST_DIR/memory-check"
if [ "${VOICEBOX_CHECK_LEAKS:-0}" = "1" ]; then
    # Permit complete inspection of this disposable test executable only.
    cat > "$VOICEBOX_TEST_DIR/debug.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>
PLIST
    codesign --force --sign - --entitlements "$VOICEBOX_TEST_DIR/debug.plist" --timestamp=none \
        "$VOICEBOX_TEST_DIR/memory-check"
    VOICEBOX_REPORTS="$VOICEBOX_ROOT/.build/memory-diagnostics"
    mkdir -p "$VOICEBOX_REPORTS"
    set +e
    leaks --atExit -- "$VOICEBOX_TEST_DIR/memory-check" > "$VOICEBOX_REPORTS/sessions.txt" 2>&1
    VOICEBOX_LEAK_STATUS=$?
    set -e
    rg 'PASS:|Physical footprint|leaks for|STACK OF' "$VOICEBOX_REPORTS/sessions.txt" || true
    if [ "$VOICEBOX_LEAK_STATUS" -ne 0 ]; then
        set +e
        VOICEBOX_MEMORY_BASELINE=1 leaks --atExit -- "$VOICEBOX_TEST_DIR/memory-check" \
            > "$VOICEBOX_REPORTS/framework-baseline.txt" 2>&1
        set -e
        echo 'Framework-only baseline:'
        rg 'PASS:|Physical footprint|leaks for|STACK OF' "$VOICEBOX_REPORTS/framework-baseline.txt" || true
    fi
    echo "Full native diagnostic reports: $VOICEBOX_REPORTS"
    exit "$VOICEBOX_LEAK_STATUS"
else
    "$VOICEBOX_TEST_DIR/memory-check"
fi
