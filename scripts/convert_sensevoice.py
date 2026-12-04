"""Convert original SenseVoiceSmall to a compact, opt-in Core ML benchmark.

Nothing is added to the shipped model list. The FP32 Kaldi-compatible front
end and INT8-weight/FP32 recognizer are checked against PyTorch before installation.
"""
import datetime
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import numpy as np
import soundfile as sf
import sentencepiece as spm
import torch
import coremltools as ct
from sensevoice_reference import (ROOT, RAW, REPOSITORY, REVISION, CODE_REVISION,
                                 SOURCE, FbankCore, SenseVoiceCore, fbank, features, cmvn, LANGUAGES)

DEST = ROOT/'Models/sensevoice-small-int8'
WORK = ROOT/'build/sensevoice/conversion-work'
WORK.mkdir(parents=True,exist_ok=True)
DEST.mkdir(parents=True,exist_ok=True)
torch.set_num_threads(4)

def sha(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda:f.read(8*1024*1024),b''):h.update(chunk)
    return h.hexdigest()

def compare(ref,actual,minimum_psnr):
    a=np.asarray(ref,dtype=np.float32);b=np.asarray(actual,dtype=np.float32)
    assert a.shape==b.shape and np.isfinite(b).all()
    rmse=float(np.sqrt(np.mean((a.astype(np.float64)-b)**2)))
    psnr=20*np.log10(max(float(np.max(np.abs(a))),1e-9)/max(rmse,1e-12))
    cosine=float(np.sum(a.astype(np.float64)*b)/(np.linalg.norm(a.astype(np.float64))*np.linalg.norm(b.astype(np.float64))))
    result=dict(psnr=float(psnr),cosine=cosine,maxAbsoluteError=float(np.max(np.abs(a-b))),minimumPSNR=minimum_psnr)
    assert psnr>=minimum_psnr,result
    return result

def compile_package(package,name):
    temp=Path(tempfile.mkdtemp(prefix='deviceai-sensevoice-compile-'))
    try:
        subprocess.run(['xcrun','coremlcompiler','compile',str(package),str(temp)],check=True)
        compiled=temp/(package.stem+'.mlmodelc');assert (compiled/'coremldata.bin').is_file()
        target=DEST/(name+'.mlmodelc')
        if target.exists():shutil.rmtree(target)
        shutil.move(str(compiled),target)
    finally:shutil.rmtree(temp)

def probe_samples():
    root=ROOT/'build/quality/fleurs'
    samples=json.loads((root/'samples.json').read_text())
    for sample in samples:
        wave,sr=sf.read(root/sample['audio'],dtype='float32');assert sr==16000 and wave.ndim==1
        yield sample,wave

def decode(logits,tokenizer):
    ids=np.asarray(logits)[0].argmax(-1).tolist()
    tokens=[];previous=None
    for token in ids:
        if token!=previous and token!=0:tokens.append(token)
        previous=token
    return tokenizer.decode(tokens)

def main():
    assert (ROOT/'.tools/SenseVoice/REVISION').read_text().strip()==CODE_REVISION
    checkpoint_sha=sha(RAW/'model.pt');assert checkpoint_sha==(RAW/'model.pt').resolve().name
    checks=[]
    frontend=FbankCore().eval()
    fp=WORK/'Fbank.mlpackage'
    if not fp.exists():
        traced=torch.jit.trace(frontend,torch.zeros(1,1,16000))
        converted=ct.convert(traced,convert_to='mlprogram',minimum_deployment_target=ct.target.iOS18,
            inputs=[ct.TensorType(name='waveform',shape=(1,1,ct.RangeDim(400,480000,default=16000)))],
            outputs=[ct.TensorType(name='fbank',dtype=np.float32)],compute_precision=ct.precision.FLOAT32)
        converted.save(str(fp));del converted,traced
    front=ct.models.MLModel(str(fp),compute_units=ct.ComputeUnit.CPU_ONLY)
    for sample,wave in probe_samples():
        actual=front.predict({'waveform':wave[None,None]})['fbank'][0]
        expected=fbank(wave).numpy()
        result=compare(expected,actual,50);result.update(component='Fbank FP32',sample=sample['id'],passed=True)
        checks.append(result);print('FRONTEND:',result,flush=True)
    compile_package(fp,'Fbank')
    del front,frontend
    model=SenseVoiceCore().eval()
    # Some original FFN activations exceed FP16's 65504 maximum (measured
    # 71857 on en_us-1675). Preserving LayerNorm alone cannot repair values
    # already overflowed by a preceding linear/residual operation. Keep FP32
    # activation arithmetic; compact only the stored weights, then validate
    # every pinned fixture rather than assuming FP16 is numerically safe.
    baseline=WORK/'RecognizerFP32.mlpackage'
    if not baseline.exists():
        example=(torch.zeros(1,128,560),torch.tensor([0],dtype=torch.int32))
        with torch.no_grad():traced=torch.jit.trace(model,example,check_trace=False)
        converted=ct.convert(traced,convert_to='mlprogram',minimum_deployment_target=ct.target.iOS18,
            inputs=[ct.TensorType(name='features',shape=(1,ct.RangeDim(1,500,default=128),560)),
                    ct.TensorType(name='language_id',shape=(1,),dtype=np.int32)],
            outputs=[ct.TensorType(name='logits',dtype=np.float32)],compute_precision=ct.precision.FLOAT32)
        converted.save(str(baseline));del converted,traced
    compact=WORK/'Recognizer.mlpackage'
    if not compact.exists():
        full=ct.models.MLModel(str(baseline),skip_model_load=True)
        config=ct.optimize.coreml.OptimizationConfig(global_config=ct.optimize.coreml.OpLinearQuantizerConfig(
            mode='linear_symmetric',dtype=np.int8,granularity='per_channel'))
        compressed=ct.optimize.coreml.linear_quantize_weights(full,config=config)
        compressed.save(str(compact));del full,compressed
    tokenizer=spm.SentencePieceProcessor(model_file=str(RAW/'chn_jpn_yue_eng_ko_spectok.bpe.model'))
    for package,name,floor in [(baseline,'Recognizer FP32',50),(compact,'Recognizer INT8',25)]:
        runtime=ct.models.MLModel(str(package),compute_units=ct.ComputeUnit.CPU_ONLY)
        for sample,wave in probe_samples():
            x=features(wave)
            with torch.no_grad():expected=model(x,torch.tensor([0])).numpy()
            actual=runtime.predict({'features':x.numpy(),'language_id':np.array([0],np.int32)})['logits']
            result=compare(expected,actual,floor)
            result.update(component=name,sample=sample['id'],passed=True,
                frameArgmaxAgreement=float(np.mean(expected.argmax(-1)==actual.argmax(-1))),
                originalOutput=decode(expected,tokenizer),convertedOutput=decode(actual,tokenizer))
            assert result['frameArgmaxAgreement']>=0.97,result
            checks.append(result);print('RECOGNIZER:',result,flush=True)
        del runtime
    compile_package(compact,'Recognizer')
    (DEST/'frontend.json').write_text(json.dumps(dict(sampleRate=16000,frameLength=400,frameShift=160,
        lfrM=7,lfrN=6,dither=0,queryFrames=4,blankId=0,cmvn=cmvn().tolist(),languages=LANGUAGES),ensure_ascii=False))
    (DEST/'vocabulary.json').write_text(json.dumps([tokenizer.id_to_piece(i) for i in range(tokenizer.get_piece_size())],ensure_ascii=False))
    shutil.copy2(ROOT/'.tools/SenseVoice/LICENSE',DEST/'Code-LICENSE.txt')
    manifest=dict(originalRepository=REPOSITORY,originalRevision=REVISION,originalCheckpointSHA256=checkpoint_sha,
        sourceCodeRepository='https://github.com/QwenAudio/SenseVoice',sourceCodeRevision=CODE_REVISION,sourceCodeSHA256=sha(SOURCE),
        convertedLocally=True,createdAt=datetime.datetime.now(datetime.timezone.utc).isoformat(),
        precision='INT8 per-channel weights / FP32 recognition; FP32 fbank',originalWeightBytes=(RAW/'model.pt').stat().st_size,
        numericalSafety='FP32 activations: original FFN output exceeds FP16 range on en_us-1675; blanket FP16 rejected',
        versions={name:importlib.metadata.version(name) for name in ['torch','torchaudio','coremltools','sentencepiece']},
        validation=checks,benchmarkOnly=False,frontend=dict(dither=0,chunkSeconds=30,language='auto'),
        files={str(p.relative_to(DEST)):dict(bytes=p.stat().st_size,sha256=sha(p)) for p in sorted(DEST.rglob('*')) if p.is_file() and p.name!='conversion.json'})
    (DEST/'conversion.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2)+'\n')
    print('READY:',DEST,'bytes',sum(x['bytes'] for x in manifest['files'].values()),flush=True)
    # Packages are reproducible intermediate conversions; keep only the checked
    # compiled candidate, manifests and exact original-source provenance.
    shutil.rmtree(WORK)

if __name__=='__main__':main()
