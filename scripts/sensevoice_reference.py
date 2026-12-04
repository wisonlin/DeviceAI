"""Pinned SenseVoice research reference, without importing training services.

The encoder classes are taken verbatim from the pinned upstream source. Only
registry decorators are removed; checkpoint keys must load strictly. Audio is
16 kHz mono; dither=0 makes conversion and native parity checks reproducible.
"""
import ast
import json
import math
from pathlib import Path
from typing import Optional
import numpy as np
import torch
from torch import nn
import torch.nn.functional as F
import torchaudio.compliance.kaldi as kaldi
import yaml

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = 'FunAudioLLM/SenseVoiceSmall'
REVISION = '3847d57b6bdf2dd8875cb1508d2af43d80a16bf7'
CODE_REVISION = '586bbdb2b052f4fe19322581825228b6810a9fb3'
RAW = Path.home()/'.cache/huggingface/hub/models--FunAudioLLM--SenseVoiceSmall/snapshots'/REVISION
SOURCE = ROOT/'.tools/SenseVoice/model.py'
LANGUAGES = {'auto':0, 'zh':3, 'en':4, 'yue':7, 'ja':11, 'ko':12}

def cmvn():
    lines=(RAW/'am.mvn').read_text().splitlines();values=[]
    for i,line in enumerate(lines):
        if line.startswith(('<AddShift>','<Rescale>')):
            values.append(np.array([float(x) for x in lines[i+1].split()[3:-1]],dtype=np.float32))
    assert len(values)==2 and all(len(x)==560 for x in values)
    return np.stack(values)

def fbank(wave):
    wave=torch.as_tensor(wave,dtype=torch.float32).reshape(1,-1)*32768
    return kaldi.fbank(wave,num_mel_bins=80,frame_length=25,frame_shift=10,
                       dither=0,energy_floor=0,window_type='hamming',sample_frequency=16000)

def features(wave):
    fb=fbank(wave);n=fb.shape[0]
    indices=torch.arange((n+5)//6)[:,None]*6+torch.arange(7)[None,:]-3
    stacked=fb[indices.clamp(0,n-1)].reshape(-1,560)
    norm=torch.from_numpy(cmvn())
    return ((stacked+norm[0])*norm[1])[None]

class FbankCore(nn.Module):
    """Exact deterministic Kaldi front end, expressed as fixed DFT convolutions."""
    def __init__(self):
        super().__init__()
        length=400;fft=512
        # Kaldi removes frame DC, then preemphasizes with replicated first sample.
        dc=torch.eye(length)-torch.ones(length,length)/length
        pre=torch.eye(length)
        pre[0,0]=0.03
        for t in range(1,length): pre[t,t-1]=-0.97
        window=torch.hamming_window(length,periodic=False)
        phase=2*math.pi*torch.arange(257)[:,None]*torch.arange(length)[None,:]/fft
        transform=torch.diag(window)@pre@dc
        self.register_buffer('real',(torch.cos(phase)@transform)[:,None,:])
        self.register_buffer('imag',(-torch.sin(phase)@transform)[:,None,:])
        mel,_=kaldi.get_mel_banks(80,fft,16000,20,0,100,-500,1)
        self.register_buffer('mel',F.pad(mel,(0,1)))
    def forward(self,waveform):
        wave=waveform*32768
        re=F.conv1d(wave,self.real,stride=160)
        im=F.conv1d(wave,self.imag,stride=160)
        power=re.square()+im.square()
        mel=torch.matmul(self.mel,power)
        return torch.log(torch.clamp(mel,min=torch.finfo(torch.float32).eps)).transpose(1,2)

def upstream_classes():
    names={'SinusoidalPositionEncoder','PositionwiseFeedForward','MultiHeadedAttentionSANM',
           'LayerNorm','EncoderLayerSANM','SenseVoiceEncoderSmall','sequence_mask'}
    tree=ast.parse(SOURCE.read_text());selected=[]
    for node in tree.body:
        if isinstance(node,(ast.ClassDef,ast.FunctionDef)) and node.name in names:
            node.decorator_list=[];selected.append(node)
    scope=dict(torch=torch,nn=nn,F=F,Optional=Optional)
    exec(compile(ast.Module(body=selected,type_ignores=[]),str(SOURCE),'exec'),scope)
    return scope

class SenseVoiceCore(nn.Module):
    def __init__(self):
        super().__init__()
        config=yaml.safe_load((RAW/'config.yaml').read_text())
        checkpoint=torch.load(RAW/'model.pt',map_location='cpu',weights_only=True)
        if 'state_dict' in checkpoint: checkpoint=checkpoint['state_dict']
        classes=upstream_classes()
        self.encoder=classes['SenseVoiceEncoderSmall'](input_size=560,**config['encoder_conf'])
        self.embed=nn.Embedding(*checkpoint['embed.weight'].shape)
        self.ctc=nn.Module();self.ctc.ctc_lo=nn.Linear(512,checkpoint['ctc.ctc_lo.weight'].shape[0])
        self.load_state_dict(checkpoint,strict=True)
        self.register_buffer('queries',torch.tensor([1,2,14],dtype=torch.long))
        self.eval()
    def forward(self,features,language_id):
        ids=torch.cat((language_id.to(torch.long).reshape(-1),self.queries))
        x=torch.cat((self.embed(ids)[None],features),dim=1)
        # Every provided frame is valid: no padded frames or attention mask.
        # This is the upstream encoder's inference path with an all-ones mask.
        x=self.encoder.embed(x*math.sqrt(512))
        for layer in self.encoder.encoders0: x=layer(x,None)[0]
        for layer in self.encoder.encoders: x=layer(x,None)[0]
        x=self.encoder.after_norm(x)
        for layer in self.encoder.tp_encoders: x=layer(x,None)[0]
        x=self.encoder.tp_norm(x)
        return self.ctc.ctc_lo(x)
