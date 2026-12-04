"""Convert pinned original Qwen weights to a compact, stateless Core ML decoder.

The Swift caller carries the small FP16 KV cache. Each prediction returns the
new rows and a greedy next token. The same weights handle prefill and decoding.
"""
import argparse
import importlib.metadata
import json
from pathlib import Path
import shutil
import subprocess
import time

import coremltools as ct
from coremltools.optimize import coreml as optimize
import numpy as np
import torch
import torch.nn.functional as F
from transformers import AutoModelForCausalLM, AutoTokenizer

from prepare_photo_query import ROOT, SOURCE, REPOSITORY, REVISION, WEIGHTS_SHA256, sha256

WORK = ROOT / "build/photo-query"
MODEL = ROOT / "Models/qwen25-photo-query-int4"
PROMPT = ROOT / "Resources/PhotoQueryPrompt.txt"
CONTEXT = 512
SAMPLE = [
    "找2025年5月3号在杭州拍的小狗",
    "去年十一月东京的夜景",
    "前天在北京拍的照片",
    "找红色汽车和旁边的小狗",
    "5月3号在上海外滩拍的夜景",
    "照片上写着上海两个字",
    "帮我找拍到北京烤鸭的照片",
    "Show me the sunset photos from Kyoto on May 3, 2024",
]


def prompt(query):
    return f"{PROMPT.read_text().strip()}\n<|im_start|>user\n{query}<|im_end|>\n<|im_start|>assistant\n"


def normalize(x, layer):
    # The original RMSNorm accumulates in FP32, including for half weights.
    y = x.float()
    return layer.weight * (y * torch.rsqrt(y.square().mean(-1, keepdim=True) + layer.variance_epsilon)).to(x.dtype)


class Decoder(torch.nn.Module):
    def __init__(self, original):
        super().__init__()
        self.model = original.model
        self.head = original.lm_head
        self.layers = original.config.num_hidden_layers
        self.kv_heads = original.config.num_key_value_heads
        self.groups = original.config.num_attention_heads // self.kv_heads
        self.head_size = original.config.hidden_size // original.config.num_attention_heads
        inv = original.config.rope_theta ** (-torch.arange(0, self.head_size, 2).float() / self.head_size)
        phase = torch.arange(CONTEXT).float()[:, None] * inv
        phase = torch.cat((phase, phase), dim=-1)
        self.register_buffer("cosine", phase.cos().half())
        self.register_buffer("sine", phase.sin().half())

    def rotate(self, value, cos, sin):
        a, b = value[..., :self.head_size // 2], value[..., self.head_size // 2:]
        return value * cos + torch.cat((-b, a), dim=-1) * sin

    def forward(self, tokens, positions, past, mask):
        x = self.model.embed_tokens(tokens)
        length = tokens.shape[0]
        cos = self.cosine.index_select(0, positions)
        sin = self.sine.index_select(0, positions)
        new_cache = []
        for i, layer in enumerate(self.model.layers):
            h = normalize(x, layer.input_layernorm)
            attention = layer.self_attn
            q = attention.q_proj(h).reshape(length, self.kv_heads, self.groups, self.head_size)
            q = self.rotate(q.permute(1, 2, 0, 3), cos, sin)
            k = attention.k_proj(h).reshape(length, self.kv_heads, self.head_size).transpose(0, 1)
            k = self.rotate(k, cos, sin)
            v = attention.v_proj(h).reshape(length, self.kv_heads, self.head_size).transpose(0, 1)
            new_cache.extend((k, v))
            keys = torch.cat((past[2 * i], k), dim=1)
            values = torch.cat((past[2 * i + 1], v), dim=1)
            scores = torch.matmul(q * (self.head_size ** -0.5), keys.transpose(-2, -1).unsqueeze(1))
            weights = torch.softmax((scores + mask).float(), dim=-1).to(scores.dtype)
            context = torch.matmul(weights, values.unsqueeze(1)).permute(2, 0, 1, 3).reshape(length, -1)
            x = x + attention.o_proj(context)
            h = normalize(x, layer.post_attention_layernorm)
            mlp = layer.mlp
            x = x + mlp.down_proj(F.silu(mlp.gate_proj(h)) * mlp.up_proj(h))
        hidden = normalize(x[-1:], self.model.norm)
        return self.head(hidden).argmax(dim=-1).to(torch.int32), torch.stack(new_cache)


class Inputs:
    def __init__(self, decoder):
        self.cache = np.zeros((decoder.layers * 2, decoder.kv_heads, CONTEXT, decoder.head_size), np.float16)
        self.start = 0

    def features(self, tokens):
        count = len(tokens)
        mask = np.full((count, CONTEXT + count), -10_000, dtype=np.float16)
        mask[:, :self.start] = 0
        for i in range(count):
            mask[i, CONTEXT:CONTEXT + i + 1] = 0
        return {"tokens": np.asarray(tokens, dtype=np.int32),
                "positions": np.arange(self.start, self.start + count, dtype=np.int32),
                "past": self.cache, "mask": mask}

    def update(self, new_cache):
        length = new_cache.shape[2]
        self.cache[:, :, self.start:self.start + length, :] = new_cache
        self.start += length


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-only", action="store_true", help="Compare prompts on the original PyTorch model without converting.")
    args = parser.parse_args()
    source = json.loads((SOURCE / "source.json").read_text())
    assert source["revision"] == REVISION and source["repository"] == REPOSITORY
    assert sha256(SOURCE / "model.safetensors") == WEIGHTS_SHA256
    torch.set_num_threads(6)
    tokenizer = AutoTokenizer.from_pretrained(SOURCE, local_files_only=True)
    raw = AutoModelForCausalLM.from_pretrained(SOURCE, torch_dtype=torch.float32,
                                               attn_implementation="eager", local_files_only=True).eval()
    examples = []
    for query in SAMPLE:
        ids = tokenizer(prompt(query), return_tensors="pt")
        start = time.perf_counter()
        completion = raw.generate(**ids, do_sample=False, max_new_tokens=64,
                                  temperature=None, top_p=None, top_k=None)
        generated = completion[0, ids.input_ids.shape[1]:].tolist()
        item = {"query": query, "promptTokens": ids.input_ids.shape[1], "generatedTokens": len(generated),
                "text": tokenizer.decode(generated, skip_special_tokens=True).strip(),
                "seconds": time.perf_counter() - start, "tokens": generated}
        print(json.dumps({k: v for k, v in item.items() if k != "tokens"}, ensure_ascii=False), flush=True)
        examples.append(item)
    (WORK / "source-probes.json").write_text(json.dumps(examples, ensure_ascii=False, indent=2) + "\n")
    if args.source_only:
        return

    decoder = Decoder(raw.half()).eval()
    features = Inputs(decoder).features(tokenizer.encode(prompt(SAMPLE[0])))
    script = torch.jit.trace(decoder, tuple(torch.from_numpy(v) for v in features.values()), check_trace=False)
    t = ct.RangeDim(lower_bound=1, upper_bound=CONTEXT, default=1, symbol="T")
    cols = ct.RangeDim(lower_bound=CONTEXT + 1, upper_bound=2 * CONTEXT, default=CONTEXT + 1)
    converted = ct.convert(
        script, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT32, skip_model_load=True,
        inputs=[ct.TensorType(name="tokens", shape=(t,), dtype=np.int32),
                ct.TensorType(name="positions", shape=(t,), dtype=np.int32),
                ct.TensorType(name="past", shape=features["past"].shape, dtype=np.float16),
                ct.TensorType(name="mask", shape=(t, cols), dtype=np.float16)],
        outputs=[ct.TensorType(name="nextToken", dtype=np.int32), ct.TensorType(name="newCache", dtype=np.float16)])

    # Blockwise INT4 retains each group of 32 weights' scale. Core ML dedups
    # the tied token embedding and output matrix in the stored program.
    compressed = optimize.linear_quantize_weights(converted, optimize.OptimizationConfig(
        global_config=optimize.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int4",
                                                       granularity="per_block", block_size=32,
                                                       weight_threshold=4096)))
    package = WORK / "Decoder.mlpackage"
    compressed.save(str(package))
    staged = WORK / "compiled"
    if staged.exists():
        shutil.rmtree(staged)
    staged.mkdir()
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(staged)], check=True)
    check_model = ct.models.CompiledMLModel(str(staged / "Decoder.mlmodelc"), ct.ComputeUnit.CPU_ONLY)
    validation = []
    for case in examples:
        tokens = tokenizer.encode(prompt(case["query"]))
        input_builder = Inputs(decoder)
        generated = []
        for _ in range(64):
            result = check_model.predict(input_builder.features(tokens))
            input_builder.update(result["newCache"])
            token = int(result["nextToken"].item())
            generated.append(token)
            if token in [151643, 151645]:
                break
            tokens = [token]
        parsed_text = tokenizer.decode(generated, skip_special_tokens=True).strip()
        value, _ = json.JSONDecoder().raw_decode(parsed_text)
        assert set(value) == {"d", "p", "v"} and all(isinstance(v, str) for v in value.values()), parsed_text
        validation.append({"query": case["query"], "sourceText": case["text"], "convertedText": parsed_text,
                           "promptTokens": case["promptTokens"], "generatedTokens": len(generated), "passed": True})
        print(json.dumps(validation[-1], ensure_ascii=False), flush=True)

    for name in ("tokenizer.json", "tokenizer_config.json", "LICENSE"):
        shutil.copy2(SOURCE / name, staged / name)
    shutil.copy2(PROMPT, staged / "prompt.txt")
    files = {str(p.relative_to(staged)): {"bytes": p.stat().st_size, "sha256": sha256(p)}
             for p in sorted(staged.rglob("*")) if p.is_file()}
    manifest = {"originalRepository": REPOSITORY, "originalRevision": REVISION, "convertedLocally": True,
                "precision": "INT4 blockwise weights / FP16 activations / FP32 RMSNorm and softmax",
                "format": "compiled Core ML ML Program with explicit FP16 KV cache", "contextTokens": CONTEXT,
                "cacheShape": list(features["past"].shape), "files": files, "originalFiles": source["files"],
                "conversionScriptSHA256": sha256(Path(__file__)),
                "environment": {p: importlib.metadata.version(p) for p in ("torch", "coremltools", "transformers")},
                "validation": validation}
    (staged / "conversion.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    if MODEL.exists():
        shutil.rmtree(MODEL)
    shutil.move(str(staged), str(MODEL))
    print(f"Verified {len(validation)} prompts. Compiled model resources: {sum(x['bytes'] for x in files.values()):,} B")


if __name__ == "__main__":
    main()
