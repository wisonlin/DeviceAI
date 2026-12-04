#!/usr/bin/env python3
"""Reproducible original-weights Kokoro v1.1-zh → Core ML conversion.

The split frontend/backend keeps real prosody, style normalization and source
noise. No IdentityAdaIN, neutral F0 replacement, or third-party converted weights.
"""
from pathlib import Path
import hashlib
import importlib.metadata
import json
import shutil
import subprocess
import sys
import time
import numpy as np
import torch
import coremltools as ct

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Vendor/KokoroExport"))
import export_coreml as export
from kokoro import KModel
from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op
from coremltools.converters.mil.frontend.torch.ops import _get_inputs
from coremltools.converters.mil.mil import Builder as mb, types

@register_torch_op(override=True)
def rsqrt(context, node):
    # Torch traces attention's integer dimensional constant. rsqrt is a
    # floating operation in PyTorch; retain that promotion in MIL.
    value = _get_inputs(context, node, expected=1)[0]
    if not types.is_float(value.dtype): value = mb.cast(x=value, dtype="fp32")
    context.add(mb.rsqrt(x=value, name=node.name))

SOURCE = ROOT / "build/tts-research/Kokoro-82M-v1.1-zh"
DEST = ROOT / "Models/kokoro-82m-zh"

def sha(path): return hashlib.sha256(path.read_bytes()).hexdigest()

def export_dictionary():
    from pypinyin.constants import PINYIN_DICT, PHRASES_DICT
    from pypinyin_dict.phrase_pinyin_data import large_pinyin
    large_pinyin.load()
    singles = {chr(k): v.split(",")[0] for k, v in PINYIN_DICT.items()}
    phrases = {}
    for word, values in PHRASES_DICT.items():
        readings = [v[0] for v in values]
        if len(word) == len(readings) and any(singles.get(c) != p for c, p in zip(word, readings)):
            phrases[word] = readings
    output = ROOT / "Vendor/DeviceAIPhonemizers/Sources/DeviceAIPhonemizers/Resources/pinyin.json"
    output.write_text(json.dumps(dict(singles=singles, phrases=phrases), ensure_ascii=False, separators=(",", ":")))
    return dict(package="pypinyin", version=importlib.metadata.version("pypinyin"), phrasePackageVersion=importlib.metadata.version("pypinyin-dict"), bytes=output.stat().st_size, sha256=sha(output), singles=len(singles), phrases=len(phrases))

def main():
    DEST.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((SOURCE / "source-manifest.json").read_text())
    for item in manifest["files"]:
        assert sha(SOURCE / item["path"]) == item["sha256"]
    torch.set_num_threads(4)
    model = KModel(repo_id=manifest["repo"], config=str(SOURCE / "config.json"), model=str(SOURCE / manifest["weights"]), disable_complex=True).eval()
    gen = model.decoder.generator
    gen.stft = export.CustomSTFT(filter_length=gen.stft.filter_length, hop_length=gen.stft.hop_length, win_length=gen.stft.win_length)
    # Exact trig for CPU inference; do not inherit the optional ANE approximation.
    export._ane_sin = torch.sin
    phases = export.patch_sinegen_for_production(model)
    export.patch_pack_padded_sequence()
    export._compile_model = lambda *args: None
    original_convert = ct.convert
    def convert(*args, **kwargs):
        # RNN/frontend FP32 preserves duration rounding; decoder weights use FP16.
        name = kwargs["inputs"][0].name
        kwargs["compute_precision"] = ct.precision.FLOAT32 if name == "input_ids" else ct.precision.FLOAT16
        kwargs["compute_units"] = ct.ComputeUnit.CPU_ONLY
        return original_convert(*args, **kwargs)
    export.ct.convert = convert
    export_dir = ROOT / "build/tts-research/coreml-zh"
    export_dir.mkdir(exist_ok=True)
    started = time.perf_counter()
    frontend, backend = export.export_dynamic(None, model, phases, str(export_dir), trace_tokens=40, max_tokens=128)
    export.ct.convert = original_convert
    # Validation feeds the same actual frontend features into the torch and
    # Core ML decoder; its random source is therefore held exactly constant.
    front = export.KokoroModelA(model, 40, 240000, phases).eval()
    back = export.KokoroModelB(model).eval()
    voice = torch.load(SOURCE / "voices/zf_001.pt", map_location="cpu", weights_only=True)
    config = json.loads((SOURCE / "config.json").read_text())
    vocabulary = config["vocab"]
    phoneme_tool = ROOT / "Vendor/DeviceAIPhonemizers/.build/debug/tts-phonemes"
    tests = [json.loads(subprocess.check_output([str(phoneme_tool), language, text], text=True)) for language, text in [
        ("zh", "你好，欢迎使用随身智能。"),
        ("zh", "银行行长在重庆重新办理业务。"),
        ("zh", "今天是2026年10月29日。"),
        ("en", "Hello. We can generate speech directly on your phone.")
    ]]
    checks = []
    for phonemes in tests:
        assert all(c in vocabulary for c in phonemes), phonemes
        tokens = [0] + [vocabulary[c] for c in phonemes] + [0]
        ids = torch.tensor([tokens], dtype=torch.int32)
        mask = torch.ones_like(ids)
        ref = voice[len(tokens)-3].reshape(1,256)
        speed = torch.tensor([1.0]); random_phases = torch.zeros(1,9)
        with torch.no_grad(): outputs = front(ids,mask,ref,speed,random_phases)
        values = frontend.predict(dict(input_ids=ids.numpy(),attention_mask=mask.numpy(),ref_s=ref.numpy(),speed=speed.numpy(),random_phases=random_phases.numpy()))
        for i, name in enumerate(["asr","F0_pred","N_pred"]):
            a=outputs[i].numpy(); b=values[name]
            cosine=float(np.sum(a*b)/max(1e-12,float(np.linalg.norm(a)*np.linalg.norm(b))))
            checks.append(dict(phonemes=phonemes,output=name,cosine=cosine,passed=cosine>=.999))
        inputs=dict(asr=outputs[0].numpy(),F0_pred=outputs[1].numpy(),N_pred=outputs[2].numpy(),s_content=ref[:,:128].numpy(),har=outputs[3].numpy())
        with torch.no_grad(): expected=back(*[torch.from_numpy(v) for v in inputs.values()]).numpy()
        actual=backend.predict(inputs)["audio"]
        error=float(np.mean((expected-actual)**2)); power=float(np.mean(expected**2))
        snr=float(10*np.log10(max(power,1e-20)/max(error,1e-20)))
        checks.append(dict(phonemes=phonemes,output="audio",snrDB=snr,passed=snr>=25))
        print(checks[-4:],flush=True)
    assert all(x["passed"] for x in checks), checks
    for original, name in [("kokoro_frontend","Frontend"),("kokoro_backend","Decoder")]:
        output = DEST / (name + ".mlmodelc")
        if output.exists(): shutil.rmtree(output)
        subprocess.run(["xcrun","coremlcompiler","compile",str(export_dir/(original+".mlpackage")),str(DEST)],check=True)
        (DEST/(original+".mlmodelc")).rename(output)
    (DEST/"vocab.json").write_text(json.dumps(vocabulary,ensure_ascii=False))
    for name in manifest["voices"]:
        data=torch.load(SOURCE/f"voices/{name}.pt",map_location="cpu",weights_only=True).float().numpy()
        data.astype("<f4").tofile(DEST/(name+".bin"))
    shutil.copy2(SOURCE/"README.md", DEST/"MODEL-CARD.md")
    shutil.copy2(ROOT/"Vendor/KokoroExport/LICENSE", DEST/"LICENSE.txt")
    runtime=dict(sampleRate=24000,hopSize=600,maxTokens=128,voices=manifest["voices"],pipeline="kokoro-1.1-zh-split-fp32-fp16-v1")
    (DEST/"runtime.json").write_text(json.dumps(runtime,indent=2))
    dictionary=export_dictionary()
    files={str(p.relative_to(DEST)):dict(bytes=p.stat().st_size,sha256=sha(p)) for p in sorted(DEST.rglob("*")) if p.is_file() and p.name!="conversion.json"}
    result=dict(originalRepository=manifest["repo"],originalRevision=manifest["revision"],originalWeights=manifest["files"],convertedLocally=True,precision="FP32 frontend / FP16 decoder",format="Core ML mlprogram (compiled mlmodelc), PCM 24 kHz mono",conversionScriptSHA256=sha(Path(__file__)),exporterSource="Jud/kokoro-coreml@6bfc02afb237a311caee927482e58c028edb6acb",exporterSHA256={p.name:sha(p) for p in (ROOT/"Vendor/KokoroExport").glob("*.py")},validation=checks,dictionary=dictionary,conversionSeconds=time.perf_counter()-started,files=files)
    (DEST/"conversion.json").write_text(json.dumps(result,ensure_ascii=False,indent=2)+"\n")
    print("Converted locally:",sum(x["bytes"] for x in files.values()),flush=True)

if __name__ == "__main__": main()
