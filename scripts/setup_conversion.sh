#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v uv >/dev/null || { echo "Install uv from https://docs.astral.sh/uv/ first."; exit 1; }
mkdir -p .tools Models build
checkout() {
  local directory="$1" repository="$2" revision="$3"
  if [[ ! -d "$directory" ]]; then
    git clone "$repository" "$directory"
    git -C "$directory" checkout "$revision"
  fi
  [[ "$(git -C "$directory" rev-parse HEAD)" == "$revision" ]] || {
    echo "Unexpected converter revision in $directory; preserve your changes and review it."; exit 1;
  }
}
checkout .tools/whisperkittools https://github.com/argmaxinc/whisperkittools.git 84f77a83c8f530022ae55fbb1a64b3351ef63c7a
checkout .tools/Anemll https://github.com/Anemll/Anemll.git f4ad26d061dc2e426faa19f81c367343bdeb9f0d
checkout .tools/ml-stable-diffusion https://github.com/apple/ml-stable-diffusion.git ea2805dc1945be20561c77e5f6d1d9a5a637cda2
for environment in convert llm sdxl; do
  [[ -x ".venv-$environment/bin/python" ]] || uv venv --python 3.11 ".venv-$environment"
  uv pip install --python ".venv-$environment/bin/python" -r "scripts/requirements-$environment.txt"
done
uv pip install --python .venv-convert/bin/python --no-deps -e .tools/whisperkittools
uv pip install --python .venv-llm/bin/python --no-deps -e .tools/Anemll
echo "Conversion environments are ready. Original weights are downloaded separately."
