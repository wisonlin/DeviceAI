"""Fetch the original photo query model from one immutable Hugging Face revision."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "Qwen/Qwen2.5-0.5B-Instruct"
REVISION = "7ae557604adf67be50417f59c2c2f167def9a775"
WEIGHTS_SHA256 = "fdf756fa7fcbe7404d5c60e26bff1a0c8b8aa1f72ced49e7dd0210fe288fb7fe"
SOURCE = ROOT / "build/photo-query/source"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(8 * 1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    SOURCE.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(
        f"https://huggingface.co/api/models/{REPOSITORY}/revision/{REVISION}?blobs=true", timeout=30
    ) as response:
        upstream = json.load(response)
    assert upstream["sha"] == REVISION
    siblings = {item["rfilename"]: item for item in upstream["siblings"]}
    assert siblings["model.safetensors"]["lfs"]["sha256"] == WEIGHTS_SHA256
    files = {}
    for name in ("config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json",
                 "LICENSE", "README.md", "model.safetensors"):
        spec = siblings[name]
        size = spec["size"]
        expected = spec.get("lfs", {}).get("sha256")
        path = SOURCE / name
        if not path.is_file() or path.stat().st_size != size or (expected and sha256(path) != expected):
            partial = path.with_name(name + ".part")
            subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error",
                            "--retry", "2", "--max-time", "600", "--output", str(partial),
                            f"https://huggingface.co/{REPOSITORY}/resolve/{REVISION}/{name}"], check=True)
            assert partial.stat().st_size == size, name
            if expected:
                assert sha256(partial) == expected, name
            os.replace(partial, path)
        files[name] = {"bytes": size, "sha256": sha256(path)}
        print(f"{name}: {size:,} B", flush=True)
    (SOURCE / "source.json").write_text(json.dumps(
        {"repository": REPOSITORY, "revision": REVISION, "files": files}, indent=2) + "\n")


if __name__ == "__main__":
    main()
