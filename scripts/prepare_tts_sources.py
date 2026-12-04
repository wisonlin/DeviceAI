#!/usr/bin/env python3
"""Fetch pinned original Kokoro weights; never redistribute an opaque conversion."""
from pathlib import Path
import hashlib
import json
import time
import sys
from huggingface_hub import hf_hub_download

ROOT = Path(__file__).resolve().parents[1]
CANDIDATES = [
    ("hexgrad/Kokoro-82M-v1.1-zh", "01e7505bd6a7a2ac4975463114c3a7650a9f7218", "kokoro-v1_1-zh.pth", ["zf_001", "zm_010", "af_maple"]),
    ("hexgrad/Kokoro-82M", "f3ff3571791e39611d31c381e3a41a3af07b4987", "kokoro-v1_0.pth", ["zf_xiaobei", "zm_yunxi", "af_heart"]),
]

def main():
    records = []
    for repo, revision, weights, voices in CANDIDATES:
        if len(sys.argv) > 1 and sys.argv[1] != repo.split("/")[-1]: continue
        folder = ROOT / "build/tts-research" / repo.split("/")[-1]
        files = []
        for name in ["config.json", weights, "README.md", *[f"voices/{v}.pt" for v in voices]]:
            path = folder / name
            for attempt in range(4):
                try:
                    expected = "b1d8410fa44dfb5c15471fd6c4225ea6b4e9ac7fa03c98e8bea47a9928476e2b" if "1.1" in repo else "496dba118d1a58f5f3db2efc88dbdc216e0483fc89fe6e47ee1f2c53f18ad1e4"
                    if name != weights or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
                        path = Path(hf_hub_download(repo, name, revision=revision, local_dir=folder))
                    break
                except Exception:
                    if attempt == 3: raise
                    time.sleep(2)
            files.append(dict(path=name, bytes=path.stat().st_size, sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
            print(repo, name, path.stat().st_size, flush=True)
        record = dict(repo=repo, revision=revision, weights=weights, voices=voices, files=files)
        (folder / "source-manifest.json").write_text(json.dumps(record, ensure_ascii=False, indent=2) + "\n")
        records.append(record)
    records = [json.loads(p.read_text()) for p in sorted((ROOT / "build/tts-research").glob("*/source-manifest.json"))]
    (ROOT / "Models/tts-source.json").write_text(json.dumps(records, ensure_ascii=False, indent=2) + "\n")

if __name__ == "__main__": main()
