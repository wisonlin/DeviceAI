"""Run pinned ANEMLL conversion with bounded intermediate disk usage."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import coremltools as ct

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT/"Models/qwen3-8b"
command = ["bash", str(ROOT/".tools/Anemll/anemll/utils/convert_model.sh"),
           "--model", sys.argv[1], "--output", str(OUT), "--prefix", "qwen",
           "--context", "2048", "--batch", "64", "--chunk", "8", "--lut2", "6", "--lut3", "8", "--skip-check"]
resume = int(os.environ.get("DEVICEAI_QWEN_RESUME", "1"))

def require_palette(path):
    spec = ct.models.MLModel(str(path), skip_model_load=True).get_spec()
    types = [op.type for fn in spec.mlProgram.functions.values()
             for block in fn.block_specializations.values() for op in block.operations]
    if "constexpr_lut_to_dense" not in types:
        raise RuntimeError(f"Quantization did not produce palette weights: {path.name}")

for step in range(resume, 6):
    print(f"DEVICEAI CONVERSION STAGE {step}/7", flush=True)
    subprocess.run(command + ["--only", str(step)], check=True, cwd=ROOT)
    if step == 2:
        require_palette(OUT/"qwen_lm_head_lut8.mlpackage")
    if step in (3, 4):
        prefix = "FFN" if step == 3 else "prefill"
        packages = list(OUT.glob(f"qwen_{prefix}_lut6_chunk_*of08.mlpackage"))
        if len(packages) != 8: raise RuntimeError(f"Stage {step}: expected 8 chunks")
        for package in packages: require_palette(package)

# Validate the combined functions before deleting redundant individual packages.
combined = sorted(OUT.glob("qwen_FFN_PF_lut6_chunk_*of08.mlpackage"))
if len(combined) != 8: raise RuntimeError("Expected eight combined FFN/prefill packages")
for package in combined:
    functions = ct.models.MLModel(str(package), skip_model_load=True).get_spec().description.functions
    if not {"infer", "prefill"}.issubset({f.name for f in functions}):
        raise RuntimeError(f"Missing inference function: {package.name}")
for pattern in ["qwen_FFN_lut6_chunk_*of08.mlpackage", "qwen_prefill_lut6_chunk_*of08.mlpackage"]:
    for package in OUT.glob(pattern): shutil.rmtree(package)

# Compile and remove each source package after its executable asset is present.
for package in [OUT/"qwen_embeddings.mlpackage", OUT/"qwen_lm_head_lut8.mlpackage"] + combined:
    destination = package.with_suffix(".mlmodelc")
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(OUT)], check=True)
    if not (destination/"coremldata.bin").exists(): raise RuntimeError(f"Compilation incomplete: {package.name}")
    shutil.rmtree(package)

subprocess.run(command + ["--only", "7"], check=True, cwd=ROOT)
print("Core ML conversion complete. Native Swift inference is the final validation.", flush=True)
