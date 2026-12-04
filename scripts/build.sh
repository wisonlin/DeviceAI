#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -d .tools/Anemll ]]; then
  mkdir -p .tools
  git clone https://github.com/Anemll/Anemll.git .tools/Anemll
  git -C .tools/Anemll checkout f4ad26d061dc2e426faa19f81c367343bdeb9f0d
fi
exec bash scripts/build_ios.sh
