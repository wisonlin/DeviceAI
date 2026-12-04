# DeviceAI integration

Source: Apple's `ml-stable-diffusion`, revision
`ea2805dc1945be20561c77e5f6d1d9a5a637cda2`.
The original license is retained in `LICENSE.md`.

`StableDiffusionXL+Resources.swift` uses CPU text encoders for macOS GPU runs
and the iOS simulator. The locally converted INT8 CLIP-G model passes numerical
comparison on CPU but triggers an MPSGraph compiler assertion on the M1 GPU.
Physical iPhones and macOS Neural Engine validation runs retain the caller's
CPU/Neural Engine configuration.

The simulator also uses CPU for the VAE because its Core ML runtime lacks
the MPSGraph execution backend. Physical devices retain Apple's FP32 VAE
CPU/GPU configuration.

`ManagedMLModel.swift` owns a copy of each component's configuration. If a
stateless SDXL component rejects CPU/Neural Engine loading or prediction, that
component retries once on the numerically validated CPU backend. Other
components retain their original configuration. This handles the observed
asynchronous ML Program prediction failure on the M1 Neural Engine path.
Successful CPU fallback is remembered per component, model manifest and OS
version, so later images do not repeat a known failing ANE attempt.
UNet inputs are explicitly converted to their model-declared array types,
including Float16, before prediction instead of relying on implicit casts.
