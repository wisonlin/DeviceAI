"""Compare compiled INT8 Core ML components with original FP32 Torch weights."""
import os
os.environ['HF_HUB_OFFLINE']='1'
import json, types
from pathlib import Path
import numpy as np
import torch
import coremltools as ct
from transformers import M2M100Config, M2M100ForConditionalGeneration
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'Models/small100'
raw=Path(json.loads((ROOT/'Models/small100-source.json').read_text())['path'])
runtime=json.loads((OUT/'runtime.json').read_text())
fixtures=json.loads((OUT/'tokenizer-fixtures.json').read_text())
config=M2M100Config.from_json_file(str(raw/'config.json')); config._attn_implementation='eager'
model=M2M100ForConditionalGeneration.from_pretrained(str(raw), config=config, local_files_only=True, use_safetensors=True).eval()
torch.set_num_threads(4)
length=runtime['length']
def full_mask(self, mask, embeddings): return (1-mask[:,None,None,:].to(embeddings.dtype)) * -10000.0
def cross_mask(self, states, mask, shape, embeddings): return ((1-mask[:,None,None,:].to(embeddings.dtype)) * -10000.0).expand(1,1,length,length)
def causal_mask(self, mask, embeddings, cache_position, cache):
 return (torch.triu(torch.ones(length,length),diagonal=1)*-10000.0)[None,None,:,:]+(1-mask[:,None,None,:].to(embeddings.dtype))*-10000.0
model.model.encoder._update_full_mask=types.MethodType(full_mask,model.model.encoder)
model.model.decoder._update_cross_attn_mask=types.MethodType(cross_mask,model.model.decoder)
model.model.decoder._update_causal_mask=types.MethodType(causal_mask,model.model.decoder)
lookup=ct.models.CompiledMLModel(str(OUT/'Vocabulary.mlmodelc'),compute_units=ct.ComputeUnit.CPU_ONLY,function_name='embedding')
head=ct.models.CompiledMLModel(str(OUT/'Vocabulary.mlmodelc'),compute_units=ct.ComputeUnit.CPU_ONLY,function_name='projection')
encoder=ct.models.CompiledMLModel(str(OUT/'Encoder.mlmodelc'),compute_units=ct.ComputeUnit.CPU_ONLY)
decoder=ct.models.CompiledMLModel(str(OUT/'Decoder.mlmodelc'),compute_units=ct.ComputeUnit.CPU_ONLY)
checks=[]
def compare(component, expected, actual, text):
 a=np.asarray(expected,dtype=np.float64).reshape(-1); b=np.asarray(actual,dtype=np.float64).reshape(-1)
 assert np.isfinite(b).all(),component
 mse=np.mean((a-b)**2); psnr=float(20*np.log10(max(np.max(abs(a)),1e-12)/max(np.sqrt(mse),1e-12)))
 cosine=float(np.dot(a,b)/(np.linalg.norm(a)*np.linalg.norm(b)))
 assert psnr>=25 and cosine>=0.99,(component,psnr,cosine)
 checks.append(dict(component=component,text=text,psnrVsFP32=psnr,cosine=cosine,passed=True))
 print(component,round(psnr,2),round(cosine,6),flush=True)
for fixture in [fixtures[0],fixtures[2],fixtures[4]]:
 ids=np.array([[runtime['languages']['zh']]+fixture['ids']+[2]+[1]*(length-len(fixture['ids'])-2)],dtype=np.int32)
 mask=(ids!=1).astype(np.int32)
 target=np.array([[2]+[1]*(length-1)],dtype=np.int32); target_mask=(target!=1).astype(np.int32)
 with torch.no_grad():
  emb=model.model.shared(torch.from_numpy(ids).long())
  encoded=model.model.encoder(inputs_embeds=emb,attention_mask=torch.from_numpy(mask),return_dict=False)[0]
  target_emb=model.model.shared(torch.from_numpy(target).long())
  hidden=model.model.decoder(inputs_embeds=target_emb,attention_mask=torch.from_numpy(target_mask),encoder_hidden_states=encoded,encoder_attention_mask=torch.from_numpy(mask),use_cache=False,return_dict=False)[0][:,:1,:]
  logits=model.lm_head(hidden)
 # Component comparisons isolate each quantized component with identical inputs.
 actual_embedding=lookup.predict({'ids':ids})['embeddings']
 compare('Vocabulary.embedding',emb.numpy(),actual_embedding,fixture['text'])
 actual_encoder=encoder.predict({'embeddings':emb.numpy(),'mask':mask})['encoded']
 compare('Encoder',encoded[:,:len(fixture['ids'])+2].numpy(),actual_encoder[:,:len(fixture['ids'])+2],fixture['text'])
 actual_hidden=decoder.predict({'embeddings':target_emb.numpy(),'mask':target_mask,'encoded':encoded.numpy(),'source_mask':mask,'index':np.array([0],dtype=np.int32)})['hidden']
 compare('Decoder',hidden.numpy(),actual_hidden,fixture['text'])
 actual_logits=head.predict({'hidden':hidden.numpy()})['logits']
 compare('Vocabulary.projection',logits.numpy(),actual_logits,fixture['text'])
(OUT/'numerical-validation.json').write_text(json.dumps(checks,ensure_ascii=False,indent=2))
manifest=json.loads((OUT/'conversion.json').read_text()); manifest['numericalValidation']=checks
(OUT/'conversion.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2))
print('PASS',len(checks),'component probes',flush=True)
