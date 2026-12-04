"""Convert the original Chinese-CLIP ViT-B/16 weights to two Core ML models."""
import os
os.environ["HF_HUB_DISABLE_XET"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
from pathlib import Path
import json
import hashlib
import sys
import types
import shutil
import subprocess
from datetime import datetime, timezone
import numpy as np
import torch
import coremltools as ct
from PIL import Image
from huggingface_hub import hf_hub_download
from transformers import ChineseCLIPConfig, ChineseCLIPModel, BertTokenizer

REPO = "OFA-Sys/chinese-clip-vit-base-patch16"
REVISION = "36e679e65c2a2fead755ae21162091293ad37834"
ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "Models/chinese-clip-b16-int8"
DEST = Path.home() / "Library/Application Support/DeviceAI/Models/chinese-clip-b16-int8"
SEQ = 52

class ImageEncoder(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.vision = model.vision_model
        self.projection = model.visual_projection
        self.register_buffer("mean", torch.tensor([0.48145466, 0.4578275, 0.40821073]).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor([0.26862954, 0.26130258, 0.27577711]).view(1, 3, 1, 1))
    def forward(self, pixels):
        x = self.vision(pixel_values=(pixels - self.mean) / self.std, return_dict=False)[1]
        x = self.projection(x)
        return x / x.norm(dim=-1, keepdim=True)

class TextEncoder(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.text = model.text_model
        self.projection = model.text_projection
    def forward(self, input_ids, attention_mask):
        x = self.text(input_ids=input_ids, attention_mask=attention_mask, return_dict=False)[0][:, 0, :]
        x = self.projection(x)
        return x / x.norm(dim=-1, keepdim=True)

def main():
    torch.set_num_threads(4)
    torch.manual_seed(42)
    OUT.mkdir(parents=True, exist_ok=True)
    config_path = hf_hub_download(REPO, "config.json", revision=REVISION)
    weights_path = hf_hub_download(REPO, "pytorch_model.bin", revision=REVISION)
    vocab_path = hf_hub_download(REPO, "vocab.txt", revision=REVISION)
    config = ChineseCLIPConfig.from_json_file(config_path)
    config._attn_implementation = "eager"
    config.vision_config._attn_implementation = "eager"
    config.text_config._attn_implementation = "eager"
    model = ChineseCLIPModel(config).eval()
    state = torch.load(weights_path, map_location="cpu", weights_only=True)
    # Older HF checkpoints serialize these fixed buffers. Current Transformers
    # regenerates the same arange values and marks them non-persistent.
    for key in ["text_model.embeddings.position_ids", "vision_model.embeddings.position_ids"]:
        positions = state.pop(key, None)
        if positions is not None:
            assert torch.equal(positions, torch.arange(positions.shape[-1]).expand_as(positions))
    model.load_state_dict(state, strict=True)
    model.requires_grad_(False)
    # BERT's default -Float32.max mask becomes -inf when lowered to FP16;
    # multiplying it by an unmasked zero can produce NaNs. -10,000 preserves
    # the softmax result while remaining representable in FP16.
    def finite_attention_mask(self, attention_mask, input_shape, device=None, dtype=None):
        return (1.0 - attention_mask[:, None, None, :].to(dtype=dtype or self.dtype)) * -10000.0
    model.text_model.get_extended_attention_mask = types.MethodType(finite_attention_mask, model.text_model)
    size = config.vision_config.image_size
    tokenizer = BertTokenizer(vocab_file=vocab_path, do_lower_case=True)
    tokens = tokenizer("一只在草地上奔跑的狗", padding="max_length", max_length=SEQ, truncation=True, return_tensors="pt")
    pixels = torch.rand(1, 3, size, size)
    fixtures = []
    for name, module, inputs, descriptors in [
        ("ImageEncoder", ImageEncoder(model).eval(), (pixels,),
         [ct.ImageType(name="image", shape=pixels.shape, scale=1/255.0, color_layout=ct.colorlayout.RGB)]),
        ("TextEncoder", TextEncoder(model).eval(), (tokens["input_ids"], tokens["attention_mask"]),
         [ct.TensorType(name="input_ids", shape=(1, SEQ), dtype=np.int32),
          ct.TensorType(name="attention_mask", shape=(1, SEQ), dtype=np.int32)]),
    ]:
        if name == "ImageEncoder" and "--resume-text" in sys.argv:
            prior = json.loads((OUT / "conversion.json").read_text())["validation"][0]
            assert np.isfinite(prior["imageCosine"]) and prior["imageCosine"] > 0.995
            fixtures.append(prior)
            continue
        print(f"Converting {name}", flush=True)
        with torch.no_grad():
            traced = torch.jit.trace(module, inputs)
        converted = ct.convert(
            traced, inputs=descriptors,
            outputs=[ct.TensorType(name="embedding")],
            minimum_deployment_target=ct.target.iOS18,
            compute_precision=ct.precision.FLOAT16,
            # M1's GPU compiler cannot lower the H/14 attention kernel on macOS
            # 26. Validate on CPU; the iPhone runtime selects CPU + Neural Engine.
            compute_units=ct.ComputeUnit.CPU_ONLY,
        )
        from coremltools.optimize.coreml import OptimizationConfig, OpLinearQuantizerConfig, linear_quantize_weights
        converted = linear_quantize_weights(converted, config=OptimizationConfig(
            global_config=OpLinearQuantizerConfig(mode="linear_symmetric", dtype=np.int8, granularity="per_channel")
        ))
        converted.save(str(OUT / f"{name}.mlpackage"))
        compiled = Path(converted.get_compiled_model_path())
        target = OUT / f"{name}.mlmodelc"
        if target.exists(): shutil.rmtree(target)
        shutil.copytree(compiled, target)
        if name == "TextEncoder":
            for query in ["一只在草地上奔跑的狗", "海边的日落", "红色汽车", "a cat on a sofa", "一只猫", "一只狗", "一辆汽车", "两只猫"]:
                encoded = tokenizer(query, padding="max_length", max_length=SEQ, truncation=True, return_tensors="pt")
                with torch.no_grad():
                    reference = module(encoded["input_ids"], encoded["attention_mask"]).numpy().reshape(-1)
                actual = converted.predict({k: encoded[k].numpy().astype(np.int32) for k in ["input_ids", "attention_mask"]})["embedding"].reshape(-1)
                cosine = float(np.dot(reference, actual) / (np.linalg.norm(reference) * np.linalg.norm(actual)))
                if not np.isfinite(cosine) or cosine < 0.995:
                    raise RuntimeError(f"Text conversion quality failed: {query}: {cosine}")
                fixtures.append({"query": query, "ids": encoded["input_ids"][0].tolist(), "cosine": cosine})
        else:
            image = Image.fromarray((pixels[0].permute(1, 2, 0).numpy() * 255).astype(np.uint8))
            rounded = torch.from_numpy(np.asarray(image).copy()).permute(2, 0, 1).float().unsqueeze(0) / 255
            with torch.no_grad(): reference = module(rounded).numpy().reshape(-1)
            actual = converted.predict({"image": image})["embedding"].reshape(-1)
            cosine = float(np.dot(reference, actual) / (np.linalg.norm(reference) * np.linalg.norm(actual)))
            if not np.isfinite(cosine) or cosine < 0.995:
                raise RuntimeError(f"Image conversion quality failed: {cosine}")
            fixtures.append({"imageCosine": cosine})
            from PIL import ImageOps
            for image_file in ["cats.png", "dog.png", "car.jpg"]:
                fixture = ROOT / "build/fixtures" / image_file
                if not fixture.is_file(): raise RuntimeError("Run prepare_test_fixtures.sh before conversion")
                picture = ImageOps.fit(Image.open(fixture).convert("RGB"), (size,size), method=Image.Resampling.BICUBIC)
                tensor = torch.from_numpy(np.asarray(picture).copy()).permute(2,0,1).float().unsqueeze(0)/255
                with torch.no_grad(): reference = module(tensor).numpy().reshape(-1)
                actual = converted.predict({"image":picture})["embedding"].reshape(-1)
                similarity = float(np.dot(reference,actual)/(np.linalg.norm(reference)*np.linalg.norm(actual)))
                if not np.isfinite(similarity) or similarity < .995: raise RuntimeError(f"Image parity failed: {image_file}: {similarity}")
                fixtures.append({"image":image_file,"imageCosine":similarity,"inputSHA256":hashlib.sha256(fixture.read_bytes()).hexdigest()})
    shutil.copy2(vocab_path, OUT / "vocab.txt")
    def digest(path):
        h = hashlib.sha256()
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(8 * 1024 * 1024), b""): h.update(chunk)
        return h.hexdigest()
    manifest = {"originalRepository": REPO, "originalRevision": REVISION, "convertedLocally": True,
                "imageSize": size, "sequenceLength": SEQ, "precision": "INT8 weights / FP16 compute",
                "createdAt": datetime.now(timezone.utc).isoformat(), "validation": fixtures,
                "originalCheckpointSHA256": digest(Path(weights_path)),
                "conversionScriptSHA256": digest(Path(__file__)),
                "embeddingDimension": config.projection_dim,
                "files": {str(p.relative_to(OUT)): {"bytes": p.stat().st_size, "sha256": digest(p)}
                          for p in OUT.rglob("*") if p.is_file() and (".mlmodelc/" in str(p) or p.name == "vocab.txt")}}
    (OUT / "conversion.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2, allow_nan=False))
    assert manifest["originalCheckpointSHA256"] == "7b7b583c210c867410bc6bdb8a55fe14eec62999e0a9ea31ff222dc501f9cfbe"
    print("RESOURCE_BYTES:",sum(v["bytes"] for v in manifest["files"].values()),flush=True)
    print(f"READY: {OUT}", flush=True)

if __name__ == "__main__":
    main()
