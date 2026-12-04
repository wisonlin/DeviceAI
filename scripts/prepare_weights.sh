#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Models build
case "${1:-}" in
  speech)
    .venv-convert/bin/python scripts/download_weights.py openai/whisper-small \
      --revision 973afd24965f72e36ca33b3055d56a652f456b4d \
      --pattern '*.json' --pattern '*.txt' --pattern model.safetensors --pattern 'LICENSE*' \
      --report Models/whisper-small-source.json ;;
  photos)
    .venv-convert/bin/python scripts/download_weights.py OFA-Sys/chinese-clip-vit-huge-patch14 \
      --revision 503e16b560aff94c1922f13a86a7693d36957a4f \
      --pattern '*.json' --pattern vocab.txt --pattern pytorch_model.bin --pattern 'LICENSE*' \
      --report Models/clip-source.json ;;
  language)
    .venv-llm/bin/python scripts/download_weights.py Qwen/Qwen3-4B-Instruct-2507 \
      --revision cdbee75f17c01a7cc42f958dc650907174af0554 \
      --pattern '*.json' --pattern '*.safetensors' --pattern '*.jinja' --pattern '*.txt' --pattern 'LICENSE*' \
      --report Models/qwen-mobile-source.json ;;
  image)
    .venv-sdxl/bin/python scripts/download_weights.py stabilityai/stable-diffusion-xl-base-1.0 \
      --revision 462165984030d82259a11f4367a4eed129e94a7b \
      --pattern model_index.json --pattern '*/config.json' --pattern 'scheduler/*.json' --pattern 'tokenizer/*' --pattern 'tokenizer_2/*' \
      --pattern '*/*.fp16.safetensors' --pattern 'LICENSE*' \
      --report Models/sdxl-source.json ;;
  *) echo "Usage: bash scripts/prepare_weights.sh speech|photos|language|image"; exit 2 ;;
esac
