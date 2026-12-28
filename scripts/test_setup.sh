#!/bin/bash
# Integration test. Uses the uv cache, with network access needed on a cold cache.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
support="$(mktemp -d "${TMPDIR:-/tmp}/voicebox-setup.XXXXXX")"
trap 'rm -rf "$support"' EXIT
export VOICEBOX_APP_SUPPORT="$support" PYTHONPYCACHEPREFIX="$support/pycache" HF_HOME="$support/hf-cache"
venv="$support/venv"
setup="$root/backend/setup_env.sh"

# Simulate quitting after the old environment was renamed but before deletion finished.
mkdir -p "$support"/{.venv-removing,history,hf-cache,pycache}
touch "$support"/{.venv-removing,history,hf-cache,pycache}/sentinel
bash "$setup" "$venv"
[ ! -e "$support/.venv-removing" ] && [ ! -e "$support/pycache/sentinel" ] || exit 1
echo 'PASS: interrupted reinstall cleaned up'

# Leave package metadata behind so uv considers the broken installation satisfied.
rm "$venv"/lib/python3.12/site-packages/soxr/soxr_ext*.so
touch "$venv/sentinel"
bash "$setup" "$venv"
[ ! -e "$venv/sentinel" ]
"$venv/bin/python" -c 'import soxr, kokoro'
[ -f "$support/history/sentinel" ] && [ -f "$support/hf-cache/sentinel" ] || exit 1
echo 'PASS: damaged environment rebuilt with history and model cache preserved'
