#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
SOURCE=$(.venv-llm/bin/python -c 'import json; print(json.load(open("Models/qwen-source.json"))["path"])')
export ANEMLL_VENV="$ROOT/.venv-llm"
export HF_HUB_OFFLINE=1
export HF_HUB_DISABLE_TELEMETRY=1
export PYTHONPATH="$ROOT/scripts/conversion_runtime:${PYTHONPATH:-}"
export DEVICEAI_CONVERSION_ONLY=1
.venv-llm/bin/python scripts/convert_qwen_staged.py "$SOURCE" "$@"
unset DEVICEAI_CONVERSION_ONLY
.venv-llm/bin/python scripts/install_model.py qwen
