"""Convert the original SDXL checkpoint with Apple's converter.

Two integration adaptations: public/offline model loading and lazy exclusion of
SD3-only DiffusionKit imports. SDXL conversion math is unchanged.
"""
import os
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
from pathlib import Path
import json
import shutil
import sys
import types
import torch
import numpy as np
import coremltools as ct
from diffusers import DiffusionPipeline, AutoencoderKL
from transformers import CLIPTextModel, CLIPTextModelWithProjection, CLIPTokenizer

ROOT = Path(__file__).resolve().parents[1]
repository = ROOT/".tools/ml-stable-diffusion"
sys.path.insert(0, str(repository))
torch.set_num_threads(4)
source_path = repository/"python_coreml_stable_diffusion/torch2coreml.py"
source = source_path.read_text()
sd3_import = "from diffusionkit.tests.torch2coreml import (\n    convert_mmdit_to_mlpackage,\n    convert_vae_to_mlpackage\n)"
if source.count(sd3_import) != 1: raise RuntimeError("Upstream changed; review conversion integration")
source = source.replace(sd3_import, "# SD3 is outside this SDXL conversion.")
module = types.ModuleType("deviceai_sdxl_converter")
module.__file__ = str(source_path)
# chunk_mlprogram imports torch2coreml back; bind the adapted module before
# executing it so that circular import does not reload the SD3-only dependency.
sys.modules["python_coreml_stable_diffusion.torch2coreml"] = module
exec(compile(source, str(source_path), "exec"), module.__dict__)
raw = Path(json.loads((ROOT/"Models/sdxl-source.json").read_text())["path"])
output = ROOT/"Models/sdxl-base"
def offline_pipeline(args):
    # A resumed quantization/chunking run needs only the converted UNet.
    # Its original 5 GB checkpoint may have been pruned after tracing.
    reuse_unet = Path(module._get_out_path(args, "unet")).exists()
    if reuse_unet:
        return types.SimpleNamespace(
            unet=types.SimpleNamespace(config=types.SimpleNamespace(**json.loads((raw / "unet/config.json").read_text()))),
            vae=AutoencoderKL.from_pretrained(raw / "vae", variant="fp16", torch_dtype=torch.float16, local_files_only=True),
            text_encoder=CLIPTextModel.from_pretrained(raw / "text_encoder", variant="fp16", torch_dtype=torch.float16, local_files_only=True),
            text_encoder_2=CLIPTextModelWithProjection.from_pretrained(raw / "text_encoder_2", variant="fp16", torch_dtype=torch.float16, local_files_only=True),
            tokenizer=CLIPTokenizer.from_pretrained(raw / "tokenizer", local_files_only=True),
            tokenizer_2=CLIPTokenizer.from_pretrained(raw / "tokenizer_2", local_files_only=True),
        )
    return DiffusionPipeline.from_pretrained(str(raw), torch_dtype=torch.float16,
        variant="fp16", use_safetensors=True, local_files_only=True)
module.get_pipeline = offline_pipeline
validation_path = output / "validation.json"
checks = json.loads(validation_path.read_text()) if validation_path.exists() else []
original_report = module.report_correctness
def checked_report(original, converted, prefix):
    if not np.isfinite(original).all() or not np.isfinite(converted).all():
        raise RuntimeError(f"Non-finite output during {prefix}")
    psnr = original_report(original, converted, prefix)
    checks.append({"stage": prefix, "psnr": float(psnr)})
    (output / "validation.json").write_text(json.dumps(checks, indent=2, allow_nan=False))
    return psnr
module.report_correctness = checked_report
def quantize_without_loading(path, name, bits):
    path = Path(path)
    if not path.exists(): return
    marker = path.with_suffix(".int8.complete")
    if marker.exists() and marker.stat().st_mtime >= path.stat().st_mtime: return
    model = ct.models.MLModel(str(path), skip_model_load=True)
    # Per-tensor 4-bit weights produced visible artifacts in both Swift and HF
    # pipelines. Use per-channel INT8 for the denoiser and text encoders.
    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpLinearQuantizerConfig(
            mode="linear_symmetric", dtype=np.int8, granularity="per_channel"),
        op_type_configs={"gather": None})
    quantized = ct.optimize.coreml.linear_quantize_weights(model, config=config)
    quantized.save(str(path))
    marker.write_text("Quantized. Native image generation is required for final validation.\n")
module._quantize_weights = quantize_without_loading
encoders_only = "--encoders-only" in sys.argv
low_disk = "--low-disk" in sys.argv
args = module.parser_spec().parse_args([
    "--model-version", "stabilityai/stable-diffusion-xl-base-1.0", "--xl-version",
    "--convert-vae-decoder", "--convert-text-encoder",
    *([] if encoders_only else ["--convert-unet"]),
    "--compute-unit", "CPU_AND_GPU", "--attention-implementation", "SPLIT_EINSUM",
    "--quantize-nbits", "8",
    *([] if low_disk else ["--check-output-correctness"]), "-o", str(output),
])
module.main(args)
if encoders_only:
    print("CONVERTED: SDXL VAE and text encoders. UNet conversion is still required.", flush=True)
    raise SystemExit(0)
# Quantize first, then chunk. Upstream's --chunk-unet in the initial invocation
# chunks BEFORE quantization and would leave the mobile chunks at FP16.
args.mlpackage_path = module._get_out_path(args, "unet")
args.remove_original = False
args.merge_chunks_in_pipeline_model = False
module.chunk_mlprogram.main(args)
resources = output/"Resources"
resources.mkdir(exist_ok=True)
for original, target in [("vae_decoder", "VAEDecoder"), ("text_encoder", "TextEncoder"),
                         ("text_encoder_2", "TextEncoder2"), ("unet_chunk1", "UnetChunk1"),
                         ("unet_chunk2", "UnetChunk2")]:
    package = Path(module._get_out_path(args, original))
    compiled = resources / f"{target}.mlmodelc"
    # Apple's helper skips existing outputs. A resumed conversion may have
    # changed precision, so never silently reuse older compiled weights.
    if compiled.exists() and package.stat().st_mtime > compiled.stat().st_mtime:
        shutil.rmtree(compiled)
    module._compile_coreml_model(str(package), str(resources), target)
for name in ["vocab.json", "merges.txt"]:
    shutil.copy2(raw/"tokenizer"/name, resources/name)
print("CONVERTED: SDXL base 1.0, 1024x1024, INT8 text and chunked UNet", flush=True)
