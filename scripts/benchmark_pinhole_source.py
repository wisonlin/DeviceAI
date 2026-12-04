"""Research-only original Pinhole-M pipeline; this is not an iPhone benchmark."""
import argparse
import hashlib
import importlib.util
import json
import platform
import time
from pathlib import Path

import torch
from diffusers import AutoencoderTiny
from safetensors.torch import load_file
from transformers import CLIPTextConfig, CLIPTextModel, CLIPTokenizer

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--device', choices=['cpu', 'mps'], default='cpu')
parser.add_argument('--steps', type=int, default=20)
args = parser.parse_args()
torch.set_num_threads(4)
raw = ROOT / 'build/image-research'
source = raw / 'pinhole-m'
assert hashlib.sha256((source / 'pinhole.py').read_bytes()).hexdigest() == 'fc8e21c3e4ec8cec576935e6d9ac8509ccd66f6c19f03ade88a31f93cf0ff920'
assert hashlib.sha256((source / 'model.safetensors').read_bytes()).hexdigest() == '6f9a00c534729a9696dfac82251a36b045d8e186c0f6ba2c1d034f023b67a7c7'
for name, proof in json.loads((raw / 'source-checksums.json').read_text()).items():
    path = ROOT / name
    assert path.stat().st_size == proof['bytes']
    assert hashlib.file_digest(path.open('rb'), 'sha256').hexdigest() == proof['sha256']
spec = importlib.util.spec_from_file_location('original_pinhole', source / 'pinhole.py')
original = importlib.util.module_from_spec(spec)
spec.loader.exec_module(original)
config = json.loads((source / 'config.json').read_text())
device, dtype = args.device, torch.float32
if device == 'mps':
    assert torch.backends.mps.is_available()

def sync():
    if device == 'mps':
        torch.mps.synchronize()

started = time.perf_counter()
model = original.PinholeDiT(**config['arch'])
model.load_state_dict(load_file(source / 'model.safetensors'), strict=True)
text = CLIPTextModel(CLIPTextConfig.from_pretrained(raw / 'clip', local_files_only=True))
# Use the original OpenAI checkpoint with safe, weights-only deserialization.
state = torch.load(raw / 'clip/pytorch_model.bin', map_location='cpu', weights_only=True)
text_state = {k: v for k, v in state.items() if k.startswith('text_model.')}
# Older OpenAI checkpoints persisted this constant buffer; current Transformers
# recreates it. Verify its exact value before omitting only that non-weight key.
positions = text_state.pop('text_model.embeddings.position_ids', None)
if positions is not None:
    assert torch.equal(positions, torch.arange(text.config.max_position_embeddings).unsqueeze(0))
text.load_state_dict(text_state, strict=True)
del text_state
del state
vae = AutoencoderTiny.from_pretrained(raw / 'taesd', local_files_only=True, use_safetensors=True)
tokenizer = CLIPTokenizer.from_pretrained(raw / 'clip', local_files_only=True)
# Only loading is adapted to local pinned files; sampling/normalization/decoding
# below directly invoke the reviewed upstream implementation, without edits.
pipe = original.Pinhole.__new__(original.Pinhole)
pipe.model, pipe.text, pipe.vae = (m.eval().to(device, dtype) for m in [model, text, vae])
pipe.config, pipe.tokenizer, pipe.device, pipe.dtype = config, tokenizer, device, dtype
pipe.mean = torch.tensor(config['latent_stats']['mean'], device=device, dtype=dtype).view(1, -1, 1, 1)
pipe.std = torch.tensor(config['latent_stats']['std'], device=device, dtype=dtype).view(1, -1, 1, 1)
pipe.null_ctx, pipe.null_pooled = pipe.encode([''])
sync()
load_seconds = time.perf_counter() - started
counts = {name: sum(p.numel() for p in m.parameters()) for name, m in [('generator', model), ('textEncoder', text), ('autoencoder', vae), ('decoder', vae.decoder)]}
output = raw / ('pinhole-source-' + device)
output.mkdir(exist_ok=True)
result = dict(environment='macOS source PyTorch; NOT iPhone or Core ML', host=platform.platform(),
              torch=torch.__version__, device=device, threads=4, steps=args.steps, cfg=4,
              resolution=[256, 256], loadSeconds=load_seconds, parameters=counts,
              cacheCondition='Original files were SHA-256 verified before timing; OS file cache may be warm', runs=[])
prompts = ['sticker of a smiling orange fox', 'flat icon of a cozy green house', 'pixel art of a retro blue rocket']
print(json.dumps({k:v for k,v in result.items() if k!='runs'}), flush=True)
for index, prompt in enumerate(prompts):
    sync()
    start = time.perf_counter()
    image = pipe(prompt, n=1, steps=args.steps, cfg=4, seed=index)[0]
    assert image.size == (256, 256)
    image.save(output / f'{index}.png')
    sync()
    record = dict(prompt=prompt, seed=index, seconds=time.perf_counter()-start,
                  firstInference=index==0, image=str((output/f'{index}.png').relative_to(ROOT)))
    result['runs'].append(record)
    (output / 'metrics.json').write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(record), flush=True)
