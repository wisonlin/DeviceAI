#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/sensevoice .tools/SenseVoice
.venv-convert/bin/python -u scripts/download_weights.py FunAudioLLM/SenseVoiceSmall \
 --revision 3847d57b6bdf2dd8875cb1508d2af43d80a16bf7 \
 --pattern model.pt --pattern '*.yaml' --pattern '*.json' --pattern '*.mvn' --pattern '*.model' \
 --report Models/sensevoice-source.json
.venv-convert/bin/python - <<'PY'
import hashlib,requests
from pathlib import Path
revision='586bbdb2b052f4fe19322581825228b6810a9fb3'
for name in ['model.py','LICENSE']:
 r=requests.get(f'https://raw.githubusercontent.com/QwenAudio/SenseVoice/{revision}/{name}',timeout=60)
 r.raise_for_status()
 if name=='model.py':assert hashlib.sha256(r.content).hexdigest()=='d57f26dd0c914a3613b145b30a91354b2315ddcc978072c24eccae7ff57b1c05'
 Path('.tools/SenseVoice',name).write_bytes(r.content)
Path('.tools/SenseVoice/REVISION').write_text(revision+'\n')
PY
