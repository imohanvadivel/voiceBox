# VoiceBox — common developer tasks.
#
#   make build          debug build of the Swift app
#   make app            release build/VoiceBox.app (icon, backend, ad-hoc signature)
#   make run            build + run the debug app against ./backend
#   make open           build the release bundle and open it
#   make dev-env        create the dev Python venv (.venv-dev) for backend work
#   make test-backend   run backend pytest suite (fast tests only)
#   make clean          remove build artifacts

SHELL := /bin/bash
ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
VENV  ?= $(ROOT)/.venv-dev
PYTHON := $(VENV)/bin/python

.PHONY: all build app run open dev-env test-backend test-service test-memory clean help

all: build

help:
	@sed -n '3,10p' $(firstword $(MAKEFILE_LIST)) | sed 's/^# \{0,1\}//'

build:
	@source "$(ROOT)/scripts/toolchain.sh" && configure_sdk && swift build

app:
	@"$(ROOT)/scripts/build_app.sh"

run:
	@"$(ROOT)/scripts/run_dev.sh"

open: app
	@open "$(ROOT)/build/VoiceBox.app"

$(PYTHON):
	@bash "$(ROOT)/backend/setup_env.sh" "$(VENV)"
	@"$(VENV)/bin/python" -m pip install -q -r "$(ROOT)/backend/requirements-dev.txt"

dev-env: $(PYTHON)

test-backend: $(PYTHON)
	@cd "$(ROOT)/backend" && "$(PYTHON)" -m pytest -q tests

test-service:
	@bash "$(ROOT)/scripts/test_service.sh"

test-memory:
	@bash "$(ROOT)/scripts/test_memory.sh"

clean:
	rm -rf "$(ROOT)/.build" "$(ROOT)/build"
	find "$(ROOT)/backend" -name '__pycache__' -type d -prune -exec rm -rf {} +
	rm -rf "$(ROOT)/backend/.pytest_cache"
