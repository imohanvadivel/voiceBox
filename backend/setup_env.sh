#!/bin/bash
# VoiceBox backend environment setup.
#
# Usage: setup_env.sh <venv_path>
#
# Creates a Python 3.12 virtualenv using uv (installing uv if needed) and installs
# backend requirements into it. The macOS app runs this with a minimal PATH and
# streams stdout to the user, so progress lines are prefixed with "==> " and we
# avoid relying on anything outside of /usr/bin and /bin unless we find it first.

set -euo pipefail

export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$HOME/.homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
# Keep uv output readable when streamed into a non-TTY log view.
export UV_NO_PROGRESS=1
export NO_COLOR=1

step() { printf '==> %s\n' "$*"; }
fail() { printf '==> ERROR: %s\n' "$*" >&2; printf '==> ERROR: %s\n' "$*"; exit 1; }

if [ $# -lt 1 ] || [ -z "${1:-}" ]; then
    fail "usage: setup_env.sh <venv_path>"
fi

VENV="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REQUIREMENTS="$SCRIPT_DIR/requirements.txt"
[ -f "$REQUIREMENTS" ] || fail "requirements.txt not found next to setup_env.sh ($REQUIREMENTS)"

find_uv() {
    if command -v uv >/dev/null 2>&1; then
        command -v uv
        return 0
    fi
    local candidate
    for candidate in \
        "$HOME/.local/bin/uv" \
        "$HOME/.cargo/bin/uv" \
        "/opt/homebrew/bin/uv" \
        "$HOME/.homebrew/bin/uv" \
        "/usr/local/bin/uv"; do
        if [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

step "Looking for uv"
if UV="$(find_uv)"; then
    step "Found uv at $UV"
else
    step "uv not found; installing it (https://astral.sh/uv)"
    command -v curl >/dev/null 2>&1 || fail "curl is required to install uv"
    if ! curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh; then
        fail "Failed to install uv. Check your internet connection and try again."
    fi
    UV="$(find_uv)" || fail "uv was installed but could not be located"
    step "Installed uv at $UV"
fi
"$UV" --version | sed 's/^/==> /'

step "Creating Python 3.12 environment at $VENV"
mkdir -p "$(dirname "$VENV")"
# uv downloads a managed CPython 3.12 if none is available locally.
if [ -x "$VENV/bin/python" ] && "$VENV/bin/python" -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)' 2>/dev/null; then
    step "Reusing existing environment"
else
    rm -rf "$VENV"
    "$UV" venv --python 3.12 "$VENV" 2>&1 | sed 's/^/    /' || true
    [ -x "$VENV/bin/python" ] || fail "Could not create the Python 3.12 environment"
fi
step "Python: $("$VENV/bin/python" --version 2>&1)"

step "Installing packages (PyTorch, transformers, Kokoro, ...). This can take several minutes."
set +e
"$UV" pip install --python "$VENV/bin/python" -r "$REQUIREMENTS" 2>&1 | sed 's/^/    /'
status=${PIPESTATUS[0]}
set -e
[ "$status" -eq 0 ] || fail "Package installation failed (exit $status)"

step "Installing English language data for Kokoro (spaCy en_core_web_sm)"
if "$VENV/bin/python" -c 'import en_core_web_sm' >/dev/null 2>&1; then
    step "Already installed"
else
    spacy_ok=0
    # Primary: official GitHub release asset.
    if "$UV" pip install --python "$VENV/bin/python" \
        "en_core_web_sm @ https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl" \
        2>&1 | sed 's/^/    /' && "$VENV/bin/python" -c 'import en_core_web_sm' >/dev/null 2>&1; then
        spacy_ok=1
    else
        # Fallback: Hugging Face mirror (its wheel has a non-standard filename, so
        # download it under a valid name and install without touching spaCy itself).
        step "GitHub download failed; trying the Hugging Face mirror"
        tmpdir="$(mktemp -d)"
        whl="$tmpdir/en_core_web_sm-3.7.1-py3-none-any.whl"
        if curl -LsSf --retry 2 -o "$whl" \
            "https://huggingface.co/spacy/en_core_web_sm/resolve/main/en_core_web_sm-any-py3-none-any.whl" \
            && "$UV" pip install --python "$VENV/bin/python" --no-deps "$whl" 2>&1 | sed 's/^/    /' \
            && "$VENV/bin/python" -c 'import en_core_web_sm' >/dev/null 2>&1; then
            spacy_ok=1
        fi
        rm -rf "$tmpdir"
    fi
    if [ "$spacy_ok" -ne 1 ]; then
        step "Warning: could not install en_core_web_sm now; Kokoro will try to fetch it on first use"
    fi
fi

step "Verifying installation"
if ! "$VENV/bin/python" - <<'PY' 2>&1 | sed 's/^/    /'
import importlib, sys
mods = ["fastapi", "uvicorn", "torch", "transformers", "huggingface_hub", "soundfile", "librosa", "numpy"]
missing = []
for m in mods:
    try:
        importlib.import_module(m)
    except Exception as exc:  # noqa: BLE001
        missing.append(f"{m}: {exc}")
for m in ["kokoro"]:
    try:
        importlib.import_module(m)
    except Exception as exc:  # noqa: BLE001
        print(f"warning: optional module {m} failed to import: {exc}")
if missing:
    print("missing: " + "; ".join(missing))
    sys.exit(1)
import torch
print(f"torch {torch.__version__}, mps available: {torch.backends.mps.is_available()}")
PY
then
    fail "Installed packages failed to import"
fi
# Pipeline above masks the python exit code under some shells; double check.
"$VENV/bin/python" -c 'import fastapi, uvicorn, torch, transformers, huggingface_hub, soundfile' >/dev/null 2>&1 \
    || fail "Installed packages failed to import"

if ! command -v espeak-ng >/dev/null 2>&1; then
    step "Note: espeak-ng not found. English works without it; for better non-English Kokoro voices run: brew install espeak-ng"
fi

step "Setup complete"
