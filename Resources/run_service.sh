#!/bin/bash
# Invoked by the bundled per-user LaunchAgent, without opening the VoiceBox UI.
set -euo pipefail

VOICEBOX_RESOURCES="$(cd "$(dirname "$0")" && pwd)"
VOICEBOX_SUPPORT="${VOICEBOX_APP_SUPPORT:-$HOME/Library/Application Support/VoiceBox}"
mkdir -p "$VOICEBOX_SUPPORT"
# A missing environment is repaired from the app; don't retry continuously at login.
[ -x "$VOICEBOX_SUPPORT/venv/bin/python" ] && [ ! -e "$VOICEBOX_SUPPORT/.setup-incomplete" ] || exit 0

export VOICEBOX_APP_SUPPORT="$VOICEBOX_SUPPORT"
export VOICEBOX_BACKGROUND_SERVICE=1
export HF_HOME="$VOICEBOX_SUPPORT/hf-cache"
export PYTHONPATH="$VOICEBOX_RESOURCES/backend"
# Bytecode goes to Application Support: writing __pycache__ into the signed bundle breaks its signature.
export PYTHONPYCACHEPREFIX="$VOICEBOX_SUPPORT/pycache"
export PYTORCH_ENABLE_MPS_FALLBACK=1
export TOKENIZERS_PARALLELISM=false
export HF_HUB_DISABLE_TELEMETRY=1
unset VOICEBOX_PARENT_PID PYTHONHOME VIRTUAL_ENV

cd "$VOICEBOX_RESOURCES/backend"
# launchd supplies no writable bundle-relative log path. Append to the usual app log.
exec "$VOICEBOX_SUPPORT/venv/bin/python" -u -m voicebox_backend.server --port 0 \
    >> "$VOICEBOX_SUPPORT/backend.log" 2>&1
