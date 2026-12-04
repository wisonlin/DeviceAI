"""Cross-check the Swift pipeline with HF scheduling, text encoders and VAE."""
from pathlib import Path
from types import SimpleNamespace
import json
import numpy as np
import torch
import coremltools as ct
from diffusers import AutoencoderKL, StableDiffusionXLPipeline, DPMSolverMultistepScheduler
from transformers import CLIPTextModel, CLIPTextModelWithProjection, CLIPTokenizer

root = Path(__file__).resolve().parents[1]
raw = Path(json.loads((root / "Models/sdxl-source.json").read_text())["path"])
torch.set_num_threads(4)


class CompiledUNet(torch.nn.Module):
    def __init__(self):
        super().__init__()
        config = json.loads((raw / "unet/config.json").read_text())
        config.setdefault("time_cond_proj_dim", None)
        self.config = SimpleNamespace(**config)
        self.add_embedding = SimpleNamespace(linear_1=SimpleNamespace(in_features=2816))
        self.dtype = torch.float32
        self.device = torch.device("cpu")
        self.model = ct.models.MLModel(
            str(root / "Models/sdxl-base/Stable_Diffusion_version_stabilityai_stable-diffusion-xl-base-1.0_unet.mlpackage"),
            compute_units=ct.ComputeUnit.CPU_AND_GPU)

    def forward(self, sample, timestep, encoder_hidden_states, added_cond_kwargs, **kwargs):
        output = self.model.predict({
            "sample": sample.numpy().astype(np.float16),
            "timestep": np.array([float(timestep)] * sample.shape[0], dtype=np.float16),
            "encoder_hidden_states": encoder_hidden_states.numpy().transpose(0, 2, 1)[:, :, None, :].astype(np.float16),
            "text_embeds": added_cond_kwargs["text_embeds"].numpy().astype(np.float16),
            "time_ids": added_cond_kwargs["time_ids"].numpy().astype(np.float16),
        })
        return (torch.from_numpy(next(iter(output.values())).astype(np.float32)),)


pipe = StableDiffusionXLPipeline(
    vae=AutoencoderKL.from_pretrained(raw / "vae", variant="fp16", local_files_only=True),
    text_encoder=CLIPTextModel.from_pretrained(raw / "text_encoder", variant="fp16", local_files_only=True),
    text_encoder_2=CLIPTextModelWithProjection.from_pretrained(raw / "text_encoder_2", variant="fp16", local_files_only=True),
    tokenizer=CLIPTokenizer.from_pretrained(raw / "tokenizer", local_files_only=True),
    tokenizer_2=CLIPTokenizer.from_pretrained(raw / "tokenizer_2", local_files_only=True),
    unet=CompiledUNet(),
    scheduler=DPMSolverMultistepScheduler.from_pretrained(raw / "scheduler", local_files_only=True),
    add_watermarker=False,
)
image = pipe(
    prompt="A small orange cat sitting on a wooden windowsill, warm afternoon sunlight, a green plant, detailed natural photography",
    negative_prompt="blurry, low quality", width=1024, height=1024,
    num_inference_steps=20, guidance_scale=7, generator=torch.Generator().manual_seed(42),
).images[0]
image.save(root / "build/sdxl-hf-pipeline-coreml-unet.png")
print("SAVED: build/sdxl-hf-pipeline-coreml-unet.png", flush=True)
