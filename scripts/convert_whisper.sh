#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .tools Models build
if [[ ! -d .tools/whisperkittools ]]; then
  git clone https://github.com/argmaxinc/whisperkittools.git .tools/whisperkittools
  git -C .tools/whisperkittools checkout 84f77a83c8f530022ae55fbb1a64b3351ef63c7a
fi
if [[ ! -x .venv-convert/bin/python ]]; then
  uv venv --python 3.11 .venv-convert
  uv pip install --python .venv-convert/bin/python -e .tools/whisperkittools soundfile
fi
export HF_HUB_DISABLE_TELEMETRY=1
export HF_HUB_DISABLE_XET=1
export WANDB_MODE=disabled
.venv-convert/bin/python scripts/convert_whisper.py \
  --model-version openai/whisper-small --output-dir Models --int8 2>&1 | tee build/convert-whisper-small.log
.venv-convert/bin/python scripts/finish_whisper.py openai/whisper-small --int8
