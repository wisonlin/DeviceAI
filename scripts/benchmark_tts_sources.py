#!/usr/bin/env python3
"""Same phrases, two original Kokoro releases. macOS CPU ≠ iPhone latency."""
from pathlib import Path
import hashlib
import json
import platform
import subprocess
import threading
import time
import numpy as np
import psutil
import soundfile as sf
import torch
from kokoro import KModel
from misaki.zh import ZHG2P

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "reports/tts-samples"
OUT.mkdir(exist_ok=True)
PHRASES = [
    ("zh", "你好，欢迎使用随身智能。我们可以在手机上生成语音。"),
    ("zh", "银行行长在重庆重新办理业务。"),
    ("zh", "今天是2026年10月29日，价格是12.5元。"),
    ("en", "Hello. We can generate speech directly on your phone."),
]

class Measurement:
    def __init__(self):
        self.process = psutil.Process(); self.baseline = self.process.memory_info().rss
        self.peak = self.baseline; self.finished = threading.Event(); self.start = time.perf_counter()
        self.thread = threading.Thread(target=self.sample, daemon=True); self.thread.start()
    def sample(self):
        while not self.finished.wait(.05): self.peak = max(self.peak, self.process.memory_info().rss)
    def end(self):
        self.finished.set(); self.thread.join(); end = self.process.memory_info().rss
        return dict(seconds=time.perf_counter()-self.start, residentBaselineBytes=self.baseline, residentEndBytes=end,
                    residentPeakBytes=max(self.peak,end), samplingIntervalMilliseconds=50, memoryMetric="RSS")

def main():
    torch.set_num_threads(4)
    phoneme_tool = ROOT / "Vendor/DeviceAIPhonemizers/.build/debug/tts-phonemes"
    native = [json.loads(subprocess.check_output([str(phoneme_tool), lang, text], text=True)) for lang,text in PHRASES]
    record = dict(environment="macOS original PyTorch FP32, CPU, 4 threads; NOT iPhone or simulator", platform=platform.platform(),
                  torch=torch.__version__, cacheCondition="Original source checksums verified before loading; filesystem cache may be warm", candidates=[])
    for name, zh_voice, en_voice in [("Kokoro-82M", "zf_xiaobei", "af_heart"),("Kokoro-82M-v1.1-zh", "zf_001", "af_maple")]:
        folder=ROOT/"build/tts-research"/name
        manifest=json.loads((folder/"source-manifest.json").read_text())
        for f in manifest["files"]: assert hashlib.sha256((folder/f["path"]).read_bytes()).hexdigest()==f["sha256"]
        measurement=Measurement()
        model=KModel(repo_id=manifest["repo"], config=str(folder/"config.json"), model=str(folder/manifest["weights"])).eval()
        candidate=dict(name=name, source=manifest, load=measurement.end(), runs=[])
        legacy=ZHG2P() if name=="Kokoro-82M" else None
        for i, ((language,text), phonemes) in enumerate(zip(PHRASES,native)):
            if legacy and language=="zh": phonemes=legacy(text)[0]
            voice=zh_voice if language=="zh" else en_voice
            styles=torch.load(folder/f"voices/{voice}.pt",map_location="cpu",weights_only=True)
            count=sum(1 for c in phonemes if c in model.vocab)
            assert count+2 <= 512
            style=styles[count-1]
            measurement=Measurement(); torch.manual_seed(29)
            with torch.no_grad(): audio=model(phonemes,style).cpu().numpy().reshape(-1)
            timing=measurement.end(); duration=len(audio)/24000
            assert np.isfinite(audio).all() and duration>0
            audio_path=OUT/f"{name.lower()}-{i+1}.wav"
            sf.write(audio_path,audio,24000,subtype="PCM_16")
            run=dict(text=text,language=language,voice=voice,phonemes=phonemes,output=str(audio_path.relative_to(ROOT)),
                     audioDurationSeconds=duration,realTimeFactor=timing["seconds"]/duration,firstInference=i==0,**timing)
            candidate["runs"].append(run);print(name,json.dumps(run,ensure_ascii=False),flush=True)
        record["candidates"].append(candidate)
        (ROOT/"reports/tts-source-comparison.json").write_text(json.dumps(record,ensure_ascii=False,indent=2)+"\n")
        del model

if __name__=="__main__": main()
