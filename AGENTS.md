# DeviceAI completion and release checks

- This is a native iPhone app. Prioritize video playback, accurate multilingual captions, persisted subtitles, and compact dedicated translation. The general writing LLM is deferred.
- Before declaring work complete or uploading a new TestFlight build, run `bash scripts/verify_ios.sh`. Fix failures and rerun affected checks. The script must exit successfully; required tests may not silently skip. It records xcresult bundles, logs, model integrity checks, and the HTML report.
- For changes to speech weights, extraction, decoding, language detection, or caption segmentation, also run `bash scripts/benchmark_speech.sh`. Compare the same pinned real-human fixtures across candidate models; inspect raw recognized text as well as displayed captions. TTS examples are smoke tests, not evidence of real-video accuracy.
- Run conversion jobs and simulator model tests sequentially. They both create large Core ML temporary caches. Ensure at least 10 GiB free for verification. Follow the retention rules below when removing build outputs. Preserve user media and saved projects.
- Update `reports/deviceai-model-report.html` with factual sizes, sources/revisions, format, measured memory/time and test outcomes. Separate simulator measurements from iPhone measurements, cold load from warm inference, and 1-step SDXL compatibility from image-quality evaluation. Never substitute estimates for measurements.
- Keep small models bundled. Large optional models must use a public service (currently Apple-hosted assets), never a server on the developer's Mac. Model conversions must use original source weights and preserve conversion manifests and checksums.
- TestFlight releases are authorized for the existing private tester. A build is delivered only once Apple processing/review and tester availability are verified. Do not claim a local archive or uploaded build is already available to testers.

## 构建与验收产物留存

2026-11-29，用户明确要求按后续用途决定是否留存。例行构建与验收的临时产物在任务结束后清理。

- **本地构建和快照。** 模拟器构建和串行验收复用 `build/iOS`。复制源码和制作候选快照时排除 `build/`。单轮创建的 DerivedData、打包副本和模型编译缓存，在确认交付、诊断和恢复完成后清理。
- **IPA。** 待上传、上传结果未定、需要重试、继续直装或明确交付原包时，按版本、构建号和导出方式保留一份验证过的 IPA。确认 TestFlight 指定私测组可安装且无需再用原包后，在报告中保留源码校验、版本号、构建号、导出方式、IPA SHA-256、ASC 构建 ID、上传与交付回执，再清理本地 IPA 和临时导出。
- **Xcode 归档与调试符号。** 2026-11-29，用户明确要求只为确认已在 App Store 上线的构建长期留存 dSYM。按 App Store Connect 的版本号和实际构建号核对，保留匹配的原 `.xcarchive` 及符号。TestFlight、模拟器和其他候选的归档与符号，在打包、交付、诊断和恢复完成后清理。
- **模型。** 模型以 `Models/` 内的已校验资源和转换清单为准，验收用的 SDXL 资源由 `prepare_runtime_models.py` 准备。保留原始测评输入、用户媒体和已保存的项目。
- **测试结果。** 普通通过的验收保留源码对应关系、测试范围、环境、通过/失败/跳过计数和必要证据。IPA 校验读取 `build/verification/latest-passed.txt` 及其指向的 `runtime-summary.json`、`ui-summary.json`，还读取 `build/quality/latest-passed.txt` 及其指向的 `summary.json`，并校对 `reports/measurements.json`。在这些路径保留当前摘要、源码与模型校验记录。完整 `.xcresult` 只在失败待查、交付仍依赖原始结果、关键性能对照或明确需要完整证据时保留。结案后先保存必要报告、指标和关键附件，再清理原始结果包或存放整包的 zip，并更新仍使用的引用。
