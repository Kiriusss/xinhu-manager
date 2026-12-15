#!/bin/zsh
set -eu
exec "$HOME/.local/opt/splash-1.8.1-arm64-macos26/python/bin/python3" -Is -B -u "$HOME/scripts/qwen4-splash-control.py" start "$@"
