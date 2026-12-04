"""Record pinned source weight sizes from the original HF repository metadata."""
import json
from pathlib import Path
from huggingface_hub import get_hf_file_metadata, hf_hub_url
ROOT=Path(__file__).resolve().parents[1]
specs=[
 ('openai/whisper-small','973afd24965f72e36ca33b3055d56a652f456b4d',['model.safetensors']),
 ('openai/whisper-large-v3-turbo','41f01f3fe87f28c78e2fbf8b568835947dd65ed9',['model.safetensors']),
 ('alirezamsh/small100','8ab680e26a596d2e3d2d2d17ae0f68df1037328c',['model.safetensors']),
 ('OFA-Sys/chinese-clip-vit-huge-patch14','503e16b560aff94c1922f13a86a7693d36957a4f',['pytorch_model.bin']),
 ('stabilityai/stable-diffusion-xl-base-1.0','462165984030d82259a11f4367a4eed129e94a7b',[
  'text_encoder/model.fp16.safetensors','text_encoder_2/model.fp16.safetensors','unet/diffusion_pytorch_model.fp16.safetensors','vae/diffusion_pytorch_model.fp16.safetensors']),
]
report={}
for repo,rev,files in specs:
 entries={}
 for file in files:
  meta=get_hf_file_metadata(hf_hub_url(repo,file,revision=rev))
  entries[file]=dict(bytes=meta.size,sha256=meta.etag)
 report[repo]=dict(revision=rev,bytes=sum(v['bytes'] for v in entries.values()),files=entries)
 (ROOT/'Models/original-sizes.json').write_text(json.dumps(report,indent=2))
 print(repo,report[repo]['bytes'],flush=True)
