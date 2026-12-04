"""Install our locally converted Whisper model and its offline tokenizer atomically."""
from pathlib import Path
import hashlib
import importlib.metadata
import json
import os
import shutil
import subprocess
import sys
import argparse
from datetime import datetime, timezone

from huggingface_hub import hf_hub_download

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("repository", nargs="?", default="openai/whisper-large-v3-turbo")
parser.add_argument("--source", type=Path)
parser.add_argument("--destination", type=Path)
parser.add_argument("--int8", action="store_true")
args = parser.parse_args()
REPO = args.repository
NAME = REPO.replace("/", "_")
SOURCE = args.source or ROOT / "Models" / NAME
DESTINATION = args.destination or Path.home() / "Library/Application Support/DeviceAI/Models" / NAME


def digest(path):
    hasher = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(8 * 1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def main():
    for name in ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"]:
        if not (SOURCE / name / "coremldata.bin").exists():
            raise RuntimeError(f"Conversion incomplete: {name}")
    # Resolve the exact raw checkpoint revision already used by the converter.
    pinned = {
        "openai/whisper-large-v3-turbo": "41f01f3fe87f28c78e2fbf8b568835947dd65ed9",
        "openai/whisper-small": "973afd24965f72e36ca33b3055d56a652f456b4d",
    }.get(REPO)
    config = Path(hf_hub_download(REPO, "config.json", revision=pinned, local_files_only=True))
    revision = config.parent.name
    if len(revision) != 40:
        raise RuntimeError("Could not determine the original model revision")
    weights = Path(hf_hub_download(REPO, "model.safetensors", revision=revision, local_files_only=True))
    weight_sha = digest(weights)
    expected_sha = weights.resolve().name
    if len(expected_sha) == 64 and weight_sha != expected_sha:
        raise RuntimeError("Original checkpoint checksum failed; do not install this conversion")
    for name in ["config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json",
                 "vocab.json", "merges.txt", "special_tokens_map.json", "normalizer.json",
                 "added_tokens.json", "preprocessor_config.json"]:
        path = hf_hub_download(REPO, name, revision=revision, local_files_only=True)
        shutil.copy2(path, SOURCE / name)
    converter_revision = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT / ".tools/whisperkittools", text=True
    ).strip()
    manifest = {
        "originalRepository": REPO,
        "originalRevision": revision,
        "originalCheckpointSHA256": weight_sha,
        "convertedLocally": True,
        "converterRepository": "https://github.com/argmaxinc/whisperkittools",
        "converterRevision": converter_revision,
        "precision": "INT8 weights / FP16 compute" if "--int8" in sys.argv else "FP16",
        "quantization": {"bits": 8, "mode": "linear_symmetric", "granularity": "per_channel"}
            if "--int8" in sys.argv else None,
        "createdAt": datetime.now(timezone.utc).isoformat(),
        "versions": {name: importlib.metadata.version(name) for name in ["torch", "coremltools", "transformers"]},
        "files": {
            str(p.relative_to(SOURCE)): {"bytes": p.stat().st_size, "sha256": digest(p)}
            for p in sorted(SOURCE.rglob("*"))
            if p.is_file() and p.name != "conversion.json" and (".mlmodelc/" in str(p) or p.suffix in {".json", ".txt"})
        },
    }
    if "--int8" in sys.argv:
        checks = json.loads((SOURCE / "int8-validation.json").read_text())
        if {x["component"] for x in checks if x["passed"]} != {"AudioEncoder", "TextDecoder"}:
            raise RuntimeError("Both INT8 components must pass numerical checks")
        manifest["quantizationValidation"] = checks
    (SOURCE / "conversion.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False))
    DESTINATION.parent.mkdir(parents=True, exist_ok=True)
    staged = DESTINATION.with_name(DESTINATION.name + ".installing")
    if staged.exists():
        shutil.rmtree(staged)
    staged.mkdir()
    for path in SOURCE.iterdir():
        if path.suffix == ".mlmodelc":
            shutil.copytree(path, staged / path.name, copy_function=os.link)
        elif path.suffix in {".json", ".txt"}:
            os.link(path, staged / path.name)
    if DESTINATION.exists():
        backup = DESTINATION.with_name(DESTINATION.name + ".previous")
        if backup.exists():
            raise RuntimeError(f"Existing backup must be reviewed before replacing: {backup}")
        DESTINATION.rename(backup)
    staged.rename(DESTINATION)
    (ROOT / "build" / f"{NAME}-conversion-report.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False))
    print(f"READY: {DESTINATION}")


if __name__ == "__main__":
    main()
