#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export ANEMLL_VENV="$PWD/.venv-llm"
source "$ANEMLL_VENV/bin/activate"
export HF_HUB_OFFLINE=1
export HF_HUB_DISABLE_TELEMETRY=1
export PYTHONPATH="$PWD/scripts/conversion_runtime:${PYTHONPATH:-}"
export DEVICEAI_CONVERSION_ONLY=1
.venv-llm/bin/python scripts/convert_qwen_mobile.py
unset DEVICEAI_CONVERSION_ONLY
.venv-llm/bin/python scripts/install_model.py qwen-mobile
