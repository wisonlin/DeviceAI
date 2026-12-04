"""Recreate pinned Pinhole native-test fixtures after the original source benchmark.

Run prepare_pinhole_research.py and benchmark_pinhole_source.py first.
This exports original Torch noise, original tokenizer inputs and source-rendered PNGs;
it does not use the Swift engine to create its own expected outputs.
"""
from pathlib import Path
import json, hashlib, shutil
import torch
from transformers import CLIPTokenizer
root=Path(__file__).resolve().parents[1];out=root/'Tests/Fixtures/Pinhole';out.mkdir(parents=True,exist_ok=True)
t=CLIPTokenizer.from_pretrained(root/'build/image-research/clip',local_files_only=True)
prompts=['','sticker of a smiling orange fox','flat icon of a cozy green house','pixel art of a retro blue rocket',"A cat's hat, red & blue!",' Hello\tWORLD\n  123 ', 'café déjà vu','a cute cat 🐱', '日本語の猫','你好，狐狸','word '*100]
cases=[]
for p in prompts:
 tokens=t(p,padding='max_length',max_length=77,truncation=True)
 cases.append(dict(prompt=p,ids=tokens['input_ids'],mask=tokens['attention_mask']))
(out/'tokens.json').write_text(json.dumps(cases,ensure_ascii=False,indent=2)+'\n')
for seed in range(3):
 x=torch.randn((1,4,32,32),generator=torch.Generator().manual_seed(seed)).numpy().astype('<f4')
 (out/f'noise-{seed}.f32').write_bytes(x.tobytes())
 shutil.copyfile(root/f'build/image-research/pinhole-source-cpu/{seed}.png',out/f'reference-{seed}.png')
proof=dict(generator='torch.randn CPU manual_seed, float32 little-endian; only fixtures use Torch noise; app uses SplitMix64 + Box-Muller',tokenizerFixText=t.fix_text is not None,sourceRevision='b7a6e42ec47f92019079562850339aeac7407ac8',files={p.name:dict(bytes=p.stat().st_size,sha256=hashlib.sha256(p.read_bytes()).hexdigest()) for p in out.iterdir() if p.is_file() and p.name!='manifest.json'})
(out/'manifest.json').write_text(json.dumps(proof,indent=2)+'\n');print(proof['tokenizerFixText'])
