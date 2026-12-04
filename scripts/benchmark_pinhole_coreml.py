"""Measure the converted research candidate on Mac Core ML CPU, not iPhone."""
import hashlib
import json
import threading
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import psutil
import torch
from PIL import Image
from transformers import CLIPTokenizer

ROOT=Path(__file__).resolve().parents[1]
MODEL=ROOT/'Models/pinhole-m-fp16'
OUT=ROOT/'build/image-research/pinhole-coreml-clean'
OUT.mkdir(exist_ok=True)
manifest=json.loads((MODEL/'conversion.json').read_text())
assert len(manifest['validation'])==20 and all(c['passed'] for c in manifest['validation'])
for name,asset in manifest['files'].items():
    p=MODEL/name;assert p.stat().st_size==asset['bytes']
    assert hashlib.file_digest(p.open('rb'),'sha256').hexdigest()==asset['sha256']
tokenizer=CLIPTokenizer.from_pretrained(MODEL,local_files_only=True)
configuration=json.loads((MODEL/'frontend.json').read_text())
mean=np.array(configuration['latent_stats']['mean'],dtype=np.float32).reshape(1,4,1,1)
std=np.array(configuration['latent_stats']['std'],dtype=np.float32).reshape(1,4,1,1)
process=psutil.Process()

class Measurement:
    def __init__(self):
        self.baseline=process.memory_info().rss;self.peak=self.baseline
        self.stop=threading.Event();self.start=time.perf_counter()
        def sample():
            while not self.stop.wait(.05):self.peak=max(self.peak,process.memory_info().rss)
        self.thread=threading.Thread(target=sample,daemon=True);self.thread.start()
    def finish(self):
        self.stop.set();self.thread.join();end=process.memory_info().rss
        return dict(seconds=time.perf_counter()-self.start,residentBaselineBytes=self.baseline,
                    residentEndBytes=end,residentPeakBytes=max(self.peak,end),samplingIntervalMilliseconds=50)

loading=Measurement()
models={name:ct.models.CompiledMLModel(str(MODEL/(name+'.mlmodelc')),compute_units=ct.ComputeUnit.CPU_ONLY) for name in ['TextEncoder','Generator','Decoder']}
def encode(prompt):
    tokens=tokenizer(prompt,padding='max_length',max_length=77,truncation=True,return_tensors='np')
    return models['TextEncoder'].predict({k:tokens[k].astype(np.int32) for k in ['input_ids','attention_mask']})
null=encode('')
result=dict(environment='macOS Core ML CPU; NOT iPhone',computeUnits='CPU_ONLY',resolution=[256,256],steps=20,cfg=4,
            modelBytes=sum(x['bytes'] for x in manifest['files'].values()),
            cacheCondition='Existing compiled models and OS file cache; not a clean-install cold load',
            loadScope='Core ML model handles and empty-prompt encoding; tokenizer already initialized',
            load=loading.finish(),runs=[])
prompts=['sticker of a smiling orange fox','flat icon of a cozy green house','pixel art of a retro blue rocket']
times=torch.linspace(1,0,21).numpy()
for seed in range(11):
    prompt=prompts[seed%3];measurement=Measurement();condition=encode(prompt)
    ctx=np.concatenate([condition['context'],null['context']],axis=0)
    pooled=np.concatenate([condition['pooled'],null['pooled']],axis=0)
    x=torch.randn((1,4,32,32),generator=torch.Generator().manual_seed(seed)).numpy()
    for i in range(20):
        velocity=models['Generator'].predict(dict(latent=np.concatenate([x,x],axis=0),
            timestep=np.full(2,times[i],dtype=np.float32),context=ctx,pooled=pooled))['velocity']
        conditional,unconditional=np.split(velocity,2)
        x=x+(times[i+1]-times[i])*(unconditional+4*(conditional-unconditional))
    image=models['Decoder'].predict(dict(latent=(x*std+mean).astype(np.float32)))['image']
    assert image.shape==(1,3,256,256) and np.isfinite(image).all()
    pixels=np.rint((np.clip(image,-1,1)[0].transpose(1,2,0)+1)*127.5).astype(np.uint8)
    Image.fromarray(pixels).save(OUT/f'{seed}.png')
    row=dict(prompt=prompt,seed=seed,firstInference=seed==0,image=str((OUT/f'{seed}.png').relative_to(ROOT)),**measurement.finish())
    reference=ROOT/f'build/image-research/pinhole-source-cpu/{seed}.png'
    if seed<3 and reference.exists():
        difference=pixels.astype(np.float32)-np.asarray(Image.open(reference),dtype=np.float32)
        mse=float(np.mean(difference*difference));row['sourceImagePSNRdB']=float(10*np.log10(255**2/max(mse,1e-12)))
        assert row['sourceImagePSNRdB']>=30, 'End-to-end converted output differs from pinned original pipeline'
    result['runs'].append(row)
    (OUT/'metrics.json').write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(row),flush=True)
warm=[r['seconds'] for r in result['runs'][1:]]
result['warmMeanSeconds']=float(np.mean(warm));result['warmP95Seconds']=float(np.percentile(warm,95))
(OUT/'metrics.json').write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
print('WARM_MEAN',result['warmMeanSeconds'],'WARM_P95',result['warmP95Seconds'],flush=True)
