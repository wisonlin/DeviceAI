"""Install complete, locally converted Core ML assets with provenance."""
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parents[1]
kind = sys.argv[1]
settings = {
    "qwen-mobile": ("qwen3-4b-instruct", ROOT / "Models/qwen3-4b-instruct", ".tools/Anemll",
             "Qwen/Qwen3-4B-Instruct-2507", "qwen-mobile-source.json", "4-bit FFN, 6-bit embeddings and head, FP16 compute"),
    "qwen": ("qwen3-8b", ROOT / "Models/qwen3-8b", ".tools/Anemll",
             "Qwen/Qwen3-8B", "qwen-source.json", "FP16 embeddings, 6-bit FFN, 8-bit LM head"),
    "sdxl": ("sdxl-base", ROOT / "Models/sdxl-base/Resources", ".tools/ml-stable-diffusion",
             "stabilityai/stable-diffusion-xl-base-1.0", "sdxl-source.json", "INT8 text encoders and chunked UNet, FP32 VAE"),
}
name, source, converter, repo, source_report, precision = settings[kind]
report = json.loads((ROOT/"Models"/source_report).read_text())
models = list(source.glob("*.mlmodelc"))
if kind.startswith("qwen"):
    if not (source/"meta.yaml").exists() or len(models) < (6 if kind == "qwen-mobile" else 10):
        raise RuntimeError("Incomplete Qwen conversion")
else:
    for component in ["TextEncoder", "TextEncoder2", "UnetChunk1", "UnetChunk2", "VAEDecoder"]:
        if not (source/f"{component}.mlmodelc/coremldata.bin").exists():
            raise RuntimeError(f"Missing {component}")
for model in models:
    if not (model/"coremldata.bin").exists(): raise RuntimeError(f"Incomplete {model}")

def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for data in iter(lambda: f.read(8*1024*1024), b""): h.update(data)
    return h.hexdigest()

assets = models + [p for p in source.iterdir() if p.suffix in {".json", ".yaml", ".txt", ".jinja", ".model"}
                  and p.name != "conversion.json"]
raw = Path(report["path"])
original_hashes = dict(report.get("originalCheckpoints", {}))
for checkpoint in raw.rglob("*.safetensors"):
    relative = str(checkpoint.relative_to(raw))
    checksum = digest(checkpoint)
    if relative in original_hashes and original_hashes[relative] != checksum:
        raise RuntimeError(f"Original checkpoint changed: {relative}")
    original_hashes[relative] = checksum
if not original_hashes:
    raise RuntimeError("No verified original checkpoint provenance")
manifest = {
    "originalRepository": repo, "originalRevision": report["revision"], "convertedLocally": True,
    "converterRevision": subprocess.check_output(["git", "-C", str(ROOT/converter), "rev-parse", "HEAD"], text=True).strip(),
    "createdAt": datetime.now(timezone.utc).isoformat(), "precision": precision,
    "versions": {p: importlib.metadata.version(p) for p in ["torch", "coremltools", "transformers"]},
    "originalCheckpoints": original_hashes,
    "files": {}
}
validation_path = ROOT / "Models" / name / "validation.json"
if validation_path.exists():
    manifest["conversionValidation"] = json.loads(validation_path.read_text())
dest = Path.home()/"Library/Application Support/DeviceAI/Models"/name
staged = dest.with_name(name+".installing")
if dest.exists(): raise RuntimeError("Existing installation must be reviewed before replacing")
if staged.exists(): shutil.rmtree(staged)
staged.mkdir(parents=True)
for asset in assets:
    if asset.is_dir(): shutil.copytree(asset, staged/asset.name, copy_function=os.link)
    else: shutil.copy2(asset, staged/asset.name)
for license_file in raw.glob("LICENSE*"): shutil.copy2(license_file, staged/license_file.name)
for p in sorted(staged.rglob("*")):
    if p.is_file(): manifest["files"][str(p.relative_to(staged))] = {"bytes": p.stat().st_size, "sha256": digest(p)}
(staged/"conversion.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False))
staged.rename(dest)
(ROOT/"build"/f"{kind}-conversion-report.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False))
print(f"READY: {dest}", flush=True)
