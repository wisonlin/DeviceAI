"""Convert Qwen3-4B-Instruct-2507 for iPhone using the pinned ANEMLL converter."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import coremltools as ct

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "Models/qwen3-4b-instruct"
source = json.loads((ROOT / "Models/qwen-mobile-source.json").read_text())["path"]
command = ["bash", str(ROOT / ".tools/Anemll/anemll/utils/convert_model.sh"),
           "--model", source, "--output", str(OUT), "--prefix", "qwen",
           "--context", "4096", "--batch", "64", "--chunk", "4",
           "--lut1", "6", "--lut2", "4", "--lut3", "6", "--skip-check"]

def require_palette(path):
    spec = ct.models.MLModel(str(path), skip_model_load=True).get_spec()
    ops = [op.type for fn in spec.mlProgram.functions.values()
           for block in fn.block_specializations.values() for op in block.operations]
    if "constexpr_lut_to_dense" not in ops:
        raise RuntimeError(f"Conversion silently fell back to FP16: {path}")

for step in range(int(os.environ.get("DEVICEAI_QWEN_RESUME", "1")), 6):
    print(f"IPHONE CONVERSION STAGE {step}/7", flush=True)
    subprocess.run(command + ["--only", str(step)], check=True, cwd=ROOT)
    if step == 1: require_palette(OUT / "qwen_embeddings_lut6.mlpackage")
    if step == 2: require_palette(OUT / "qwen_lm_head_lut6.mlpackage")
    if step in (3, 4):
        prefix = "FFN" if step == 3 else "prefill"
        packages = list(OUT.glob(f"qwen_{prefix}_lut4_chunk_*of04.mlpackage"))
        if len(packages) != 4: raise RuntimeError("Expected four model chunks")
        for package in packages: require_palette(package)

combined = sorted(OUT.glob("qwen_FFN_PF_lut4_chunk_*of04.mlpackage"))
if len(combined) != 4: raise RuntimeError("Expected four combined model chunks")
for package in combined:
    functions = ct.models.MLModel(str(package), skip_model_load=True).get_spec().description.functions
    if not {"infer", "prefill"}.issubset({f.name for f in functions}):
        raise RuntimeError(f"Missing inference function: {package}")
for pattern in ["qwen_FFN_lut4_chunk_*of04.mlpackage", "qwen_prefill_lut4_chunk_*of04.mlpackage"]:
    for package in OUT.glob(pattern): shutil.rmtree(package)
for package in [OUT / "qwen_embeddings_lut6.mlpackage", OUT / "qwen_lm_head_lut6.mlpackage"] + combined:
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(OUT)], check=True)
    if not (package.with_suffix(".mlmodelc") / "coremldata.bin").exists():
        raise RuntimeError(f"Compilation failed: {package}")
    shutil.rmtree(package)
subprocess.run(command + ["--only", "7"], check=True, cwd=ROOT)
print("CONVERTED: Qwen3-4B Instruct, iOS 18+, context 4096. Native validation still required.", flush=True)
