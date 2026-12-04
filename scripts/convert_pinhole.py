"""Convert pinned original Pinhole-M components for research; not an app release."""
import hashlib
import importlib.util
import json
import shutil
import subprocess
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from diffusers import AutoencoderTiny
from PIL import Image
from safetensors.torch import load_file
from transformers import CLIPTextConfig, CLIPTextModel, CLIPTokenizer

ROOT = Path(__file__).resolve().parents[1]
RAW = ROOT / 'build/image-research'
SOURCE = RAW / 'pinhole-m'
OUT = ROOT / 'Models/Benchmarks/pinhole-m-fp16'
PACKAGES = RAW / 'coreml-packages'
OUT.mkdir(parents=True, exist_ok=True)
PACKAGES.mkdir(exist_ok=True)
torch.set_num_threads(4)
assert hashlib.sha256((SOURCE / 'pinhole.py').read_bytes()).hexdigest() == 'fc8e21c3e4ec8cec576935e6d9ac8509ccd66f6c19f03ade88a31f93cf0ff920'
assert hashlib.sha256((SOURCE / 'model.safetensors').read_bytes()).hexdigest() == '6f9a00c534729a9696dfac82251a36b045d8e186c0f6ba2c1d034f023b67a7c7'
proof = json.loads((RAW / 'source-checksums.json').read_text())
for relative, asset in proof.items():
    path = ROOT / relative
    assert path.stat().st_size == asset['bytes']
    assert hashlib.file_digest(path.open('rb'), 'sha256').hexdigest() == asset['sha256']
spec = importlib.util.spec_from_file_location('original_pinhole', SOURCE / 'pinhole.py')
original = importlib.util.module_from_spec(spec)
spec.loader.exec_module(original)
configuration = json.loads((SOURCE / 'config.json').read_text())
generator = original.PinholeDiT(**configuration['arch']).eval()
generator.load_state_dict(load_file(SOURCE / 'model.safetensors'), strict=True)
text = CLIPTextModel(CLIPTextConfig.from_pretrained(RAW / 'clip', local_files_only=True)).eval()
state = torch.load(RAW / 'clip/pytorch_model.bin', map_location='cpu', weights_only=True)
text_state = {k:v for k,v in state.items() if k.startswith('text_model.')}
positions = text_state.pop('text_model.embeddings.position_ids', None)
if positions is not None:
    assert torch.equal(positions, torch.arange(text.config.max_position_embeddings).unsqueeze(0))
text.load_state_dict(text_state, strict=True)
del state, text_state
tokenizer = CLIPTokenizer.from_pretrained(RAW / 'clip', local_files_only=True)
vae = AutoencoderTiny.from_pretrained(RAW / 'taesd', local_files_only=True, use_safetensors=True).eval()

class TextWrapper(torch.nn.Module):
    def forward(self, input_ids, attention_mask):
        output = text(input_ids=input_ids, attention_mask=attention_mask)
        return output.last_hidden_state, output.pooler_output

class DecoderWrapper(torch.nn.Module):
    def forward(self, latent):
        return vae.decode(latent).sample

# Register submodules so JIT treats parameters as model weights, not constants.
text_wrapper = TextWrapper(); text_wrapper.add_module('encoder', text)
decoder_wrapper = DecoderWrapper(); decoder_wrapper.add_module('autoencoder', vae)
prompts = ['sticker of a smiling orange fox', 'flat icon of a cozy green house', 'pixel art of a retro blue rocket']
tokens = tokenizer(prompts[0], padding='max_length', max_length=77, truncation=True, return_tensors='pt')
with torch.no_grad():
    context, pooled = text_wrapper(tokens.input_ids, tokens.attention_mask)
    latent = torch.randn((2, 4, 32, 32), generator=torch.Generator().manual_seed(42))
checks = []

def check(reference, actual, component, sample):
    a,b = np.asarray(reference,dtype=np.float32),np.asarray(actual,dtype=np.float32)
    assert a.shape == b.shape and np.isfinite(a).all() and np.isfinite(b).all(), (component,sample)
    rmse=float(np.sqrt(np.mean((a-b)**2)))
    scale=max(float(np.sqrt(np.mean(a*a))),1e-8)
    cosine=float(np.dot(a.ravel(),b.ravel())/max(float(np.linalg.norm(a)*np.linalg.norm(b)),1e-8))
    passed=rmse/scale < 0.05 and cosine > 0.99
    checks.append(dict(component=component,sample=sample,relativeRMSE=rmse/scale,cosine=cosine,passed=passed))
    print('PROBE',checks[-1],flush=True)
    assert passed, checks[-1]

def convert(name, module, examples, names, outputs):
    start=time.perf_counter()
    print('CONVERT',name,flush=True)
    module.eval()
    with torch.no_grad(): traced=torch.jit.trace(module,examples,strict=False)
    tensors=[ct.TensorType(name=n,shape=tuple(x.shape),dtype=np.int32 if x.dtype in [torch.int32,torch.int64] else np.float32) for n,x in zip(names,examples)]
    model=ct.convert(traced,convert_to='mlprogram',inputs=tensors,
                     outputs=[ct.TensorType(name=n,dtype=np.float32) for n in outputs],
                     minimum_deployment_target=ct.target.iOS18,
                     compute_precision=ct.precision.FLOAT16,skip_model_load=True)
    package=PACKAGES/(name+'.mlpackage');model.save(str(package))
    compiled=OUT/(name+'.mlmodelc')
    if compiled.exists(): shutil.rmtree(compiled)
    subprocess.run(['xcrun','coremlcompiler','compile',str(package),str(OUT)],check=True,capture_output=True)
    result=ct.models.CompiledMLModel(str(compiled),compute_units=ct.ComputeUnit.CPU_ONLY)
    print('COMPILED',name,'seconds',time.perf_counter()-start,flush=True)
    return result

text_core=convert('TextEncoder',text_wrapper,(tokens.input_ids,tokens.attention_mask),['input_ids','attention_mask'],['context','pooled'])
gen_core=convert('Generator',generator,(latent,torch.ones(2),context.repeat(2,1,1),pooled.repeat(2,1)),['latent','timestep','context','pooled'],['velocity'])
decoder_core=convert('Decoder',decoder_wrapper,(latent[:1],),['latent'],['image'])
images=RAW/'pinhole-coreml-cpu';images.mkdir(exist_ok=True)
metrics=[]
mean=np.array(configuration['latent_stats']['mean'],dtype=np.float32).reshape(1,4,1,1)
std=np.array(configuration['latent_stats']['std'],dtype=np.float32).reshape(1,4,1,1)

def encode(prompt):
    inputs=tokenizer(prompt,padding='max_length',max_length=77,truncation=True,return_tensors='pt')
    output=text_core.predict({k:inputs[k].numpy().astype(np.int32) for k in ['input_ids','attention_mask']})
    with torch.no_grad(): reference=text_wrapper(inputs.input_ids,inputs.attention_mask)
    for key,value in zip(['context','pooled'],reference):check(value.numpy(),output[key],'TextEncoder',prompt or '<empty>')
    return output

null=encode('')
for seed,prompt in enumerate(prompts):
    started=time.perf_counter();condition=encode(prompt)
    ctx=np.concatenate([condition['context'],null['context']],axis=0)
    pool=np.concatenate([condition['pooled'],null['pooled']],axis=0)
    x=torch.randn((1,4,32,32),generator=torch.Generator().manual_seed(seed)).numpy()
    times=torch.linspace(1,0,21).numpy()
    for index in range(20):
        sample=np.concatenate([x,x],axis=0).astype(np.float32)
        t=np.full(2,times[index],dtype=np.float32)
        velocity=gen_core.predict(dict(latent=sample,timestep=t,context=ctx,pooled=pool))['velocity']
        if index in [0,9,19]:
            with torch.no_grad():reference=generator(torch.from_numpy(sample),torch.from_numpy(t),torch.from_numpy(ctx),torch.from_numpy(pool)).numpy()
            check(reference,velocity,'Generator',prompt+f' step {index+1}')
        conditional,unconditional=np.split(velocity,2)
        x=x+(times[index+1]-times[index])*(unconditional+4*(conditional-unconditional))
    z=(x*std+mean).astype(np.float32)
    output=decoder_core.predict(dict(latent=z))['image']
    with torch.no_grad():reference=vae.decode(torch.from_numpy(z)).sample.numpy()
    check(reference,output,'Decoder',prompt)
    pixels=np.rint((np.clip(output,-1,1)[0].transpose(1,2,0)+1)*127.5).astype(np.uint8)
    Image.fromarray(pixels).save(images/f'{seed}.png')
    metrics.append(dict(prompt=prompt,seed=seed,seconds=time.perf_counter()-started,
                        includesReferenceProbes=True,image=str((images/f'{seed}.png').relative_to(ROOT))))
    print('PIPELINE',metrics[-1],flush=True)

for name in ['vocab.json','merges.txt','tokenizer_config.json','special_tokens_map.json']:
    shutil.copy2(RAW/'clip'/name,OUT/name)
shutil.copy2(SOURCE/'config.json',OUT/'frontend.json')
files={str(p.relative_to(OUT)):dict(bytes=p.stat().st_size,sha256=hashlib.file_digest(p.open('rb'),'sha256').hexdigest()) for p in OUT.rglob('*') if p.is_file() and p.name!='conversion.json'}
manifest=dict(originalRepository='nuhmanpk/pinhole-m',originalRevision='b7a6e42ec47f92019079562850339aeac7407ac8',
              convertedLocally=True,benchmarkOnly=True,precision='FP16 Core ML components; float32 inputs and outputs',
              originalGeneratorSHA256='6f9a00c534729a9696dfac82251a36b045d8e186c0f6ba2c1d034f023b67a7c7',
              sourceComponents=proof,sourceCodeSHA256='fc8e21c3e4ec8cec576935e6d9ac8509ccd66f6c19f03ade88a31f93cf0ff920',
              files=files,validation=checks,conversionScriptSHA256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest())
(OUT/'conversion.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2)+'\n')
(images/'metrics.json').write_text(json.dumps(dict(environment='macOS Core ML CPU; NOT iPhone; includes source validation probes',runs=metrics),ensure_ascii=False,indent=2)+'\n')
print('RESOURCE_BYTES',sum(x['bytes'] for x in files.values()),flush=True)
