"""Expose only validated, locally converted model assets to the iPhone app."""
from pathlib import Path
import hashlib
import json
import os
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
INSTALLED = Path.home() / "Library/Application Support/DeviceAI/Models"
DEST = ROOT / "build/model-server"
NAMES = ["openai_whisper-small", "chinese-clip-h14", "qwen3-4b-instruct", "sdxl-base"]
DEST.mkdir(parents=True, exist_ok=True)
entries = []
for name in NAMES:
    source = INSTALLED / name
    manifest_path = source / "conversion.json"
    if not manifest_path.exists(): continue
    data = manifest_path.read_bytes()
    manifest = json.loads(data, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
    if not manifest.get("convertedLocally") or not manifest.get("files"): continue
    target = DEST / name
    target.mkdir(exist_ok=True)
    for relative, asset in manifest["files"].items():
        path = Path(relative)
        if path.is_absolute() or ".." in path.parts: raise RuntimeError("Unsafe path in manifest")
        original = source / path
        if not original.is_file() or original.stat().st_size != asset["bytes"]:
            raise RuntimeError(f"Incomplete model: {name}/{relative}")
        link = target / path
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.exists():
            if os.path.samefile(original, link): continue
            link.unlink()
        os.link(original, link)
    (target / "conversion.json").write_bytes(data)
    entries.append({"id": name, "bytes": sum(x["bytes"] for x in manifest["files"].values()),
                    "manifestSHA256": hashlib.sha256(data).hexdigest()})
    print(f"READY: {name}")
temporary = DEST / "catalog.tmp"
temporary.write_text(json.dumps({"models": entries}, indent=2))
temporary.replace(DEST / "catalog.json")
hostname = subprocess.check_output(["scutil", "--get", "LocalHostName"], text=True).strip()
if "--configure-local-app" in sys.argv:
    (ROOT / "Resources/Development.json").write_text(json.dumps({"modelServer": f"http://{hostname}.local:8765"}, indent=2))
print(f"Model source: http://{hostname}.local:8765")
