"""Run the upstream conversion/correctness suite on the app's CPU+GPU backend."""
import os
import sys
import unittest
from pathlib import Path
import json
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".tools/whisperkittools"))
os.environ["HF_HUB_DISABLE_XET"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
os.environ["WANDB_MODE"] = "disabled"
import huggingface_hub
original_hub_download = huggingface_hub.hf_hub_download
REVISIONS = {
    "openai/whisper-large-v3-turbo": "41f01f3fe87f28c78e2fbf8b568835947dd65ed9",
    "openai/whisper-small": "973afd24965f72e36ca33b3055d56a652f456b4d",
}
def pinned_whisper_download(repo_id, *args, **kwargs):
    if repo_id in REVISIONS:
        kwargs["revision"] = REVISIONS[repo_id]
    return original_hub_download(repo_id, *args, **kwargs)
huggingface_hub.hf_hub_download = pinned_whisper_download
# Conversion uses the exact verified snapshot from prepare_weights.sh. Avoid
# repeated network lookups for optional Transformers files during conversion.
from transformers import WhisperForConditionalGeneration, AutoTokenizer
original_pretrained = WhisperForConditionalGeneration.from_pretrained
original_tokenizer = AutoTokenizer.from_pretrained
def local_snapshot(model_path):
    revision = REVISIONS.get(str(model_path))
    if revision:
        folder = Path.home() / ".cache/huggingface/hub" / ("models--" + model_path.replace("/", "--")) / "snapshots" / revision
        if (folder / "model.safetensors").is_file(): return str(folder)
    return model_path
def offline_model(cls, model_path, *args, **kwargs):
    folder = local_snapshot(model_path)
    if folder != model_path: kwargs["local_files_only"] = True
    return original_pretrained(folder, *args, **kwargs)
def offline_tokenizer(cls, model_path, *args, **kwargs):
    folder = local_snapshot(model_path)
    if folder != model_path: kwargs["local_files_only"] = True
    return original_tokenizer(folder, *args, **kwargs)
WhisperForConditionalGeneration.from_pretrained = classmethod(offline_model)
AutoTokenizer.from_pretrained = classmethod(offline_tokenizer)
import coremltools as ct
from argmaxtools import test_utils
from scripts.generate_model import cli, test_text_decoder

test_utils.TEST_COMPUTE_UNIT = ct.ComputeUnit.CPU_AND_GPU
# Numerical equivalence is mandatory. Device speed is measured separately using
# actual video in the native Swift app, rather than a synthetic CPU comparison.
test_utils.TEST_SKIP_SPEED_TESTS = True
test_utils._print_compute_plan = lambda *args: None
# Keep the upstream FP16 correctness tests and additionally check the compressed
# outputs against FP16 before exporting any INT8 encoder or decoder.
if "--int8" in sys.argv:
    sys.argv.remove("--int8")
    import numpy as np
    import torch
    probes = {}
    quantization_checks = []
    original_create = test_utils._create_coreml_model
    original_save = test_utils._save_coreml_asset
    def capture_probe(torch_model, torch_inputs, output_names, torch_states=None):
        probes[output_names[0]] = test_utils._create_coreml_inputs(torch_inputs)
        return original_create(torch_model, torch_inputs, output_names, torch_states)
    def save_int8(model, out_dir, fname, do_compile=True, do_remove_mlpackage=True):
        if fname in {"AudioEncoder", "TextDecoder"}:
            output = model.get_spec().description.output[0].name
            inputs = probes[output]
            reference = model.predict(inputs)[output]
            config = ct.optimize.coreml.OptimizationConfig(global_config=
                ct.optimize.coreml.OpLinearQuantizerConfig(
                    mode="linear_symmetric", dtype=np.int8, granularity="per_channel"))
            compressed = ct.optimize.coreml.linear_quantize_weights(model, config=config)
            with tempfile.TemporaryDirectory(prefix="deviceai-whisper-int8-") as temporary:
                package = Path(temporary) / (fname + ".mlpackage")
                compressed.save(str(package))
                runtime = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_AND_GPU)
                result = runtime.predict(inputs)[output]
                if not np.isfinite(result).all():
                    raise RuntimeError(f"Non-finite INT8 output: {fname}")
                psnr = float(test_utils.compute_psnr(torch.from_numpy(reference), torch.from_numpy(result)))
                if psnr < 25:
                    raise RuntimeError(f"INT8 parity failed: {fname}, PSNR={psnr}")
                quantization_checks.append({"component": fname, "psnrVsFP16": psnr,
                    "minimumPSNR": 25, "passed": True})
                print(f"INT8 CHECK: {fname}, PSNR={psnr:.2f} dB", flush=True)
                Path(out_dir).mkdir(parents=True, exist_ok=True)
                (Path(out_dir) / "int8-validation.json").write_text(
                    json.dumps(quantization_checks, indent=2))
                original_save(runtime, out_dir, fname, do_compile, do_remove_mlpackage)
        else:
            original_save(model, out_dir, fname, do_compile, do_remove_mlpackage)
    test_utils._create_coreml_model = capture_probe
    test_utils._save_coreml_asset = save_int8
# Upstream uses os.system for compilation; never treat a failed compiler as a
# successful conversion, or reuse an older compiled component after failure.
def checked_compile(package, output_dir, final_name):
    with tempfile.TemporaryDirectory(prefix="deviceai-whisper-compile-") as temporary:
        subprocess.run(["xcrun", "coremlcompiler", "compile", package, temporary], check=True)
        source = Path(temporary) / (Path(package).stem + ".mlmodelc")
        if not (source / "coremldata.bin").exists():
            raise RuntimeError(f"Compilation incomplete: {final_name}")
        target = Path(output_dir) / (final_name + ".mlmodelc")
        if target.exists(): shutil.rmtree(target)
        shutil.move(str(source), str(target))
        return str(target)
test_utils._compile_coreml_model = checked_compile
original_run = unittest.TextTestRunner.run
def checked_run(self, suite):
    result = original_run(self, suite)
    if not result.wasSuccessful():
        raise SystemExit("Whisper conversion correctness tests failed.")
    return result
unittest.TextTestRunner.run = checked_run
if "--reuse-text-decoder" in sys.argv:
    sys.argv.remove("--reuse-text-decoder")
    model_id = sys.argv[sys.argv.index("--model-version") + 1]
    output_dir = Path(sys.argv[sys.argv.index("--output-dir") + 1]) / model_id.replace("/", "_")
    checks = json.loads((output_dir / "int8-validation.json").read_text())
    decoder_check = next(x for x in checks if x["component"] == "TextDecoder" and x["passed"] and x["psnrVsFP16"] >= 25)
    assert (output_dir / "TextDecoder.mlmodelc/coremldata.bin").is_file()
    quantization_checks.append(decoder_check)
    test_text_decoder.main = lambda args: print("Reusing the decoder whose INT8 numerical check already passed.", flush=True)
if "--resume-audio" in sys.argv:
    sys.argv.remove("--resume-audio")
    assert (ROOT / "Models/openai_whisper-large-v3/TextDecoder.mlmodelc/coremldata.bin").exists()
    test_text_decoder.main = lambda args: print("Reusing the already validated TextDecoder.")
    original = test_utils._create_coreml_model
    def reuse_audio(model, inputs, output_names, states=None):
        cached = ROOT / "Models/openai_whisper-large-v3/AudioEncoder.source.mlpackage"
        if cached.exists() and "AudioEncoder" in type(model).__name__:
            print("Validating the converted AudioEncoder on CPU+GPU.", flush=True)
            return ct.models.MLModel(str(cached), compute_units=ct.ComputeUnit.CPU_AND_GPU)
        return original(model, inputs, output_names, states)
    test_utils._create_coreml_model = reuse_audio
cli()
