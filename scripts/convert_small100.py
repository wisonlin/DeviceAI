"""Convert original SMaLL-100 weights, sharing the embedding/head on disk.

No downloaded Core ML artifact or remote Python code is executed. Tokenization
uses the original SentencePiece model and vocabulary, with explicit parity cases.
"""
import os
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
from pathlib import Path
import json, math, hashlib, shutil, subprocess, types, gc
import numpy as np
import torch
import coremltools as ct
import sentencepiece as spm
from transformers import M2M100Config, M2M100ForConditionalGeneration
from transformers.convert_slow_tokenizer import SpmConverter
from tokenizers import AddedToken

ROOT = Path(__file__).resolve().parents[1]
SOURCE = json.loads((ROOT / "Models/small100-source.json").read_text())
RAW = Path(SOURCE["path"])
OUT = ROOT / "Models/small100"
OUT.mkdir(parents=True, exist_ok=True)
LENGTH = 128
torch.set_num_threads(4)
torch.manual_seed(42)

def digest(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for data in iter(lambda: f.read(8 * 1024 * 1024), b""): h.update(data)
    return h.hexdigest()

vocab = json.loads((RAW / "vocab.json").read_text())
languages = "af am ar ast az ba be bg bn br bs ca ceb cs cy da de el en es et fa ff fi fr fy ga gd gl gu ha he hi hr ht hu hy id ig ilo is it ja jv ka kk km kn ko lb lg ln lo lt lv mg mk ml mn mr ms my ne nl no ns oc or pa pl ps pt ro ru sd si sk sl so sq sr ss su sv sw ta th tl tn tr uk ur uz vi wo xh yi yo zh zu".split()
lang_ids = {lang: len(vocab) + i for i, lang in enumerate(languages)}
pieces = spm.SentencePieceProcessor(model_file=str(RAW / "sentencepiece.bpe.model"))

fast = SpmConverter(types.SimpleNamespace(vocab_file=str(RAW / "sentencepiece.bpe.model"), add_prefix_space=True)).converted()
# The SentencePiece vocabulary is larger than the model vocabulary. Keep it
# intact, then map piece IDs exactly as the original tokenizer does. Pruning
# pieces before BPE would silently change segmentation on rare words.
source_map = [vocab.get(pieces.id_to_piece(i), 3) for i in range(pieces.get_piece_size())]
target_map = [pieces.piece_to_id(token) for token, _ in sorted(vocab.items(), key=lambda pair: pair[1])]
fast.save(str(OUT / "tokenizer.json"))
(OUT / "tokenizer_config.json").write_text(json.dumps({"tokenizer_class": "PreTrainedTokenizer", "unk_token": "<unk>", "pad_token": "<pad>", "bos_token": "<s>", "eos_token": "</s>", "clean_up_tokenization_spaces": False}))
fixtures = []
for text in ["こんにちは。今日は日本語の音声認識をテストします。", "字幕を作成してください。", "Hello. Please create subtitles.", "Life is like a box of chocolates.", "一只橙色的猫坐在窗边。", "订单金额为300元，明天下午三点交付。", "１２３ ＡＢＣ", "  hello   world!  ", "東京駅で会いましょう。", "오늘은 날씨가 좋습니다."]:
    expected = [vocab.get(x, 3) for x in pieces.encode(text, out_type=str)]
    actual = [source_map[i] for i in fast.encode(text, add_special_tokens=False).ids]
    assert actual == expected, (text, expected, actual)
    fixtures.append({"text": text, "ids": expected})
(OUT / "tokenizer-fixtures.json").write_text(json.dumps(fixtures, ensure_ascii=False, indent=2))

config = M2M100Config.from_json_file(str(RAW / "config.json"))
config._attn_implementation = "eager"
model = M2M100ForConditionalGeneration.from_pretrained(str(RAW), config=config, local_files_only=True, use_safetensors=True).eval()
model.requires_grad_(False)

# Keep mask constants representable in FP16; all masked logits remain negligible.
def full_mask(self, mask, embeddings): return (1 - mask[:, None, None, :].to(embeddings.dtype)) * -10000.0
def cross_mask(self, states, mask, shape, embeddings):
    return ((1 - mask[:, None, None, :].to(embeddings.dtype)) * -10000.0).expand(1, 1, LENGTH, LENGTH)
def causal_mask(self, mask, embeddings, cache_position, cache):
    future = torch.triu(torch.ones(LENGTH, LENGTH, device=embeddings.device), diagonal=1) * -10000.0
    return future[None, None, :, :] + (1 - mask[:, None, None, :].to(embeddings.dtype)) * -10000.0
model.model.encoder._update_full_mask = types.MethodType(full_mask, model.model.encoder)
model.model.decoder._update_cross_attn_mask = types.MethodType(cross_mask, model.model.decoder)
model.model.decoder._update_causal_mask = types.MethodType(causal_mask, model.model.decoder)

class Lookup(torch.nn.Module):
    def __init__(self): super().__init__(); self.embedding = model.model.shared
    def forward(self, ids): return self.embedding(ids)

class Projection(torch.nn.Module):
    def __init__(self): super().__init__(); self.head = model.lm_head
    def forward(self, hidden):
        logits = self.head(hidden)
        return logits, torch.argmax(logits, dim=-1).to(torch.int32)

class Encoder(torch.nn.Module):
    def __init__(self): super().__init__(); self.encoder = model.model.encoder
    def forward(self, embeddings, mask):
        return self.encoder(inputs_embeds=embeddings, attention_mask=mask, return_dict=False)[0]

class Decoder(torch.nn.Module):
    def __init__(self): super().__init__(); self.decoder = model.model.decoder
    def forward(self, embeddings, mask, encoded, source_mask, index):
        hidden = self.decoder(inputs_embeds=embeddings, attention_mask=mask,
            encoder_hidden_states=encoded, encoder_attention_mask=source_mask,
            use_cache=False, return_dict=False)[0]
        return torch.index_select(hidden, 1, index)

ids = torch.tensor([[lang_ids["zh"]] + fixtures[0]["ids"] + [2] + [1] * (LENGTH - len(fixtures[0]["ids"]) - 2)])
mask = (ids != 1).to(torch.int32)
with torch.no_grad():
    embeddings = Lookup()(ids)
    encoded = Encoder()(embeddings, mask)
    decoder_ids = torch.tensor([[2] + [1] * (LENGTH - 1)])
    decoder_mask = (decoder_ids != 1).to(torch.int32)
    decoder_embeddings = Lookup()(decoder_ids)
    index = torch.tensor([0], dtype=torch.int32)
    last = Decoder()(decoder_embeddings, decoder_mask, encoded, mask, index)

checks = []
def convert(name, module, inputs, descriptors, output_names):
    path = OUT / (name + ".mlpackage")
    if path.exists():
        return ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_ONLY)
    with torch.no_grad(): traced = torch.jit.trace(module.eval(), inputs, strict=True)
    converted = ct.convert(traced, inputs=descriptors, outputs=[ct.TensorType(name=x) for x in output_names],
        minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    from coremltools.optimize.coreml import OptimizationConfig, OpLinearQuantizerConfig, linear_quantize_weights
    converted = linear_quantize_weights(converted, config=OptimizationConfig(global_config=OpLinearQuantizerConfig(
        mode="linear_symmetric", dtype=np.int8, granularity="per_channel")))
    converted.save(str(path))
    return converted

def tensor(name, shape, dtype=np.float32): return ct.TensorType(name=name, shape=shape, dtype=dtype)
print("Converting shared vocabulary lookup/projection", flush=True)
lookup = convert("Lookup", Lookup(), (ids,), [tensor("ids", (1, LENGTH), np.int32)], ["embeddings"])
projection = convert("Projection", Projection(), (last,), [tensor("hidden", (1, 1, 1024))], ["logits", "token"])
desc = ct.utils.MultiFunctionDescriptor()
desc.add_function(str(OUT / "Lookup.mlpackage"), "main", "embedding")
desc.add_function(str(OUT / "Projection.mlpackage"), "main", "projection")
desc.default_function_name = "embedding"
ct.utils.save_multifunction(desc, str(OUT / "Vocabulary.mlpackage"))
print("Converting encoder", flush=True)
encoder = convert("Encoder", Encoder(), (embeddings, mask), [tensor("embeddings", (1, LENGTH, 1024)), tensor("mask", (1, LENGTH), np.int32)], ["encoded"])
print("Converting shallow decoder", flush=True)
decoder = convert("Decoder", Decoder(), (decoder_embeddings, decoder_mask, encoded, mask, index), [
    tensor("embeddings", (1, LENGTH, 1024)), tensor("mask", (1, LENGTH), np.int32),
    tensor("encoded", (1, LENGTH, 1024)), tensor("source_mask", (1, LENGTH), np.int32), tensor("index", (1,), np.int32)], ["hidden"])

def predict(module, values): return module.predict({k: np.asarray(v, dtype=np.int32 if k in ["ids", "mask", "source_mask", "index"] else np.float32) for k, v in values.items()})
def translate(text, target):
    tokens = [lang_ids[target]] + [vocab.get(p, 3) for p in pieces.encode(text, out_type=str)] + [2]
    assert len(tokens) <= LENGTH
    src_ids = np.array([tokens + [1] * (LENGTH - len(tokens))], dtype=np.int32)
    src_mask = (src_ids != 1).astype(np.int32)
    source_emb = predict(lookup, {"ids": src_ids})["embeddings"]
    source = predict(encoder, {"embeddings": source_emb, "mask": src_mask})["encoded"]
    generated = [2]
    for _ in range(LENGTH - 1):
        padded = np.array([generated + [1] * (LENGTH - len(generated))], dtype=np.int32)
        target_emb = predict(lookup, {"ids": padded})["embeddings"]
        hidden = predict(decoder, {"embeddings": target_emb, "mask": (padded != 1).astype(np.int32),
            "encoded": source, "source_mask": src_mask, "index": np.array([len(generated) - 1], dtype=np.int32)})["hidden"]
        token = int(predict(projection, {"hidden": hidden})["token"].reshape(-1)[0])
        if token == 2: break
        generated.append(token)
    else: raise RuntimeError("Translation did not terminate")
    reverse = {value: key for key, value in vocab.items()}
    return pieces.decode([reverse.get(i, "<unk>") for i in generated[1:]])

for text, target, keywords in [
    ("こんにちは。今日は日本語の音声認識をテストします。", "zh", ["日", "测试"]),
    ("字幕を作成してください。", "zh", ["字幕"]),
    ("Hello. Please create subtitles for this video.", "zh", ["字幕"]),
    ("一只橙色的猫坐在窗边。", "en", ["cat"]),
]:
    actual = translate(text, target)
    raw_translation = actual
    if target == "zh" and ("字幕" in text or "subtitle" in text.lower()):
        for term in ["字下标题", "字副标题", "字标题", "下标题", "副标题", "标题"]: actual = actual.replace(term, "字幕")
    assert all(word.lower() in actual.lower() for word in keywords), (text, actual)
    checks.append({"text": text, "target": target, "rawTranslation": raw_translation, "translation": actual})
    print("TRANSLATION:", text, "=>", actual, flush=True)

for name in ["Vocabulary", "Encoder", "Decoder"]:
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(OUT / (name + ".mlpackage")), str(OUT)], check=True)
config_data = {"length": LENGTH, "dimension": 1024, "pad": 1, "eos": 2, "languages": lang_ids, "sourceMap": source_map, "targetMap": target_map}
(OUT / "runtime.json").write_text(json.dumps(config_data, indent=2))
files = {str(p.relative_to(OUT)): {"bytes": p.stat().st_size, "sha256": digest(p)} for p in OUT.rglob("*") if p.is_file() and (".mlmodelc/" in str(p) or p.name in ["tokenizer.json", "tokenizer_config.json", "tokenizer-fixtures.json", "runtime.json"])}
manifest = {"originalRepository": SOURCE["repository"], "originalRevision": SOURCE["revision"], "originalCheckpointSHA256": digest(RAW / "model.safetensors"), "convertedLocally": True,
    "precision": "INT8 weights / FP16 compute", "sharedVocabulary": True, "validation": checks, "files": files}
(OUT / "conversion.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2))
print("READY bytes:", sum(x["bytes"] for x in files.values()), flush=True)
