"""Measure prompt embedding drift after quantization, using original HF weights."""
from pathlib import Path
import json
import numpy as np
import torch
import coremltools as ct
from transformers import CLIPTextModel, CLIPTextModelWithProjection, CLIPTokenizer

ROOT = Path(__file__).resolve().parents[1]
raw = Path(json.loads((ROOT / "Models/sdxl-source.json").read_text())["path"])
torch.set_num_threads(4)
prompt = "A small orange cat sitting on a wooden windowsill, warm afternoon sunlight, a green plant, detailed natural photography"
results = []
for index, cls in [(1, CLIPTextModel), (2, CLIPTextModelWithProjection)]:
    suffix = "" if index == 1 else "_2"
    tokenizer = CLIPTokenizer.from_pretrained(raw / f"tokenizer{suffix}", local_files_only=True)
    source = cls.from_pretrained(raw / f"text_encoder{suffix}", variant="fp16",
                                local_files_only=True).eval().requires_grad_(False)
    package = ROOT / f"Models/sdxl-base/Stable_Diffusion_version_stabilityai_stable-diffusion-xl-base-1.0_text_encoder{suffix}.mlpackage"
    converted = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
    for text in [prompt, "blurry, low quality"]:
        ids = tokenizer(text, max_length=77, padding="max_length", truncation=True, return_tensors="pt")["input_ids"]
        with torch.no_grad():
            reference = source(ids, output_hidden_states=True)
        actual = converted.predict({"input_ids": ids.numpy().astype(np.float32)})
        for name, target in [("hidden_embeds", reference.hidden_states[-2]),
                             ("pooled_outputs", reference.pooler_output if index == 1 else reference.text_embeds)]:
            expected = target.numpy().flatten()
            output = actual[name].flatten()
            cosine = float(np.dot(expected, output) / np.linalg.norm(expected) / np.linalg.norm(output))
            relative_error = float(np.linalg.norm(output - expected) / np.linalg.norm(expected))
            row = {"encoder": index, "prompt": text, "output": name, "cosine": cosine,
                   "relativeError": relative_error}
            results.append(row)
            print(json.dumps(row), flush=True)
    del source, converted
(ROOT / "build/sdxl-prompt-validation.json").write_text(json.dumps(results, indent=2, allow_nan=False))
if any(row["cosine"] < 0.995 for row in results):
    raise RuntimeError("Text encoder quantization does not meet the numerical acceptance threshold.")
