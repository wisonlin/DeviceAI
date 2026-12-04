"""Compare the quantized denoiser to the original checkpoint on fixed inputs."""
from pathlib import Path
import gc
import json
import sys
import numpy as np
import torch
import coremltools as ct
from diffusers import UNet2DConditionModel

root = Path(__file__).resolve().parents[1]
fixture = root / "build/sdxl-unet-reference.npz"
torch.set_num_threads(4)
if not fixture.exists():
    raw = Path(json.loads((root / "Models/sdxl-source.json").read_text())["path"])
    rng = np.random.default_rng(42)
    sample = rng.normal(size=(2, 4, 128, 128)).astype(np.float32)
    hidden = rng.normal(scale=0.5, size=(2, 77, 2048)).astype(np.float32)
    pooled = rng.normal(scale=0.5, size=(2, 1280)).astype(np.float32)
    geometry = np.array([[1024, 1024, 0, 0, 1024, 1024]] * 2, dtype=np.float32)
    model = UNet2DConditionModel.from_pretrained(
        raw / "unet", variant="fp16", torch_dtype=torch.float32,
        local_files_only=True).eval().requires_grad_(False)
    with torch.no_grad():
        expected = model(
            torch.from_numpy(sample), torch.tensor(500),
            encoder_hidden_states=torch.from_numpy(hidden),
            added_cond_kwargs={"text_embeds": torch.from_numpy(pooled),
                               "time_ids": torch.from_numpy(geometry)}).sample.numpy()
    np.savez(fixture, sample=sample, hidden=hidden, pooled=pooled,
             geometry=geometry, expected=expected)
    del model
    gc.collect()
    print("Original checkpoint reference saved.", flush=True)
data = np.load(fixture)
inputs = {
    "sample": data["sample"].astype(np.float16),
    "timestep": np.array([500, 500], dtype=np.float16),
    "encoder_hidden_states": data["hidden"].transpose(0, 2, 1)[:, :, None, :].astype(np.float16),
    "text_embeds": data["pooled"].astype(np.float16),
    "time_ids": data["geometry"].astype(np.float16),
}
if "--compiled" in sys.argv:
    for name in ["UnetChunk1", "UnetChunk2"]:
        path = root / "Models/sdxl-base/Resources" / f"{name}.mlmodelc"
        names = [item["name"] for item in json.loads((path / "metadata.json").read_text())[0]["inputSchema"]]
        model = ct.models.CompiledMLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_GPU)
        actual = model.predict({name: inputs[name] for name in names})
        inputs.update(actual)
        del model
        print(f"Checked {name}", flush=True)
else:
    package = root / "Models/sdxl-base/Stable_Diffusion_version_stabilityai_stable-diffusion-xl-base-1.0_unet.mlpackage"
    model = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_AND_GPU)
    actual = model.predict(inputs)
expected = data["expected"].flatten()
output = next(iter(actual.values())).astype(np.float32).flatten()
result = {
    "cosine": float(np.dot(expected, output) / np.linalg.norm(expected) / np.linalg.norm(output)),
    "relativeError": float(np.linalg.norm(output - expected) / np.linalg.norm(expected)),
    "finite": bool(np.isfinite(output).all()),
}
print(json.dumps(result), flush=True)
(root / "build/sdxl-unet-validation.json").write_text(json.dumps(result, indent=2, allow_nan=False))
if not result["finite"] or result["cosine"] < 0.999 or result["relativeError"] > 0.04:
    raise RuntimeError("Denoiser quantization does not meet the numerical acceptance threshold.")
