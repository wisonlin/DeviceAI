# 随身 AI · iPhone

SwiftUI 原生 iPhone App，目标设备为 iPhone 17 Pro Max，最低 iOS 18。交付 scheme 为 `DeviceAI`。苹果托管的可选生图资源需要 iOS 26 或更新版本。

- 从相册或文件导入视频、音频，使用播放器查看同步字幕，点击字幕跳转、校对、撤销。
- 提取音轨、识别、翻译显示各阶段真实百分比；首次模型加载显示不确定进度。
- 独立本地模型将日文、英文等字幕译为中文，切换原文、中文、双语，分享 SRT / VTT / TXT 或带字幕 MP4。
- 识别结果和每条译文保存到项目。重开、重启或重新导入相同文件使用缓存；只有明确选择重新转写才重新识别。
- 输入「2025 年 5 月 3 日在杭州拍的小狗」按拍摄时间和地点先筛照片，再按画面排序；也可用图找相似照片。
- 本地生成图片并保存提示词、步数、种子。
- 通用大语言模型及文字整理页暂缓提供。

字幕只保留 SenseVoiceSmall；Whisper 精确字幕已从 App 和主包移除。翻译、ViT-B/16 中文搜图和贴纸模型随包安装。旧视频、已保存字幕及译文继续使用缓存；只有明确重新转写才运行当前引擎。SDXL 为可选苹果公网下载资源，下载后离线使用。App 不配置开发者电脑地址，也不要求电脑提供模型服务。不同 AI 任务串行执行并释放模型，视频、照片和字幕在本机处理。

## 自然语言找图

在「搜图」选择「已添加」或「系统相册」，输入拍摄时间、地点和想找的画面。可点「修改」直接调整解析出的条件。只有时间和地点时结果按拍摄日期排列。常见日期、确切城市及纯画面描述走快速路径；难拆的描述再调用本地小语言模型。查询先筛元数据，再用 Chinese-CLIP 排序。

参考 PhotoSearcher 的做法，App 启动后就为已获授权的系统相册准备本机缩略图索引，无需打开搜图页，切换 App 内的页面也会继续。首次使用在主动搜索系统相册时才请求权限，部分授权只处理选中的照片，可在搜图页管理授权范围。索引按张保存；实际开始搜图、字幕、配音或生图任务时先让出算力，任务结束或取消会继续。退到系统后台时暂停空闲索引，返回前台时复用进度。搜图页可以暂停或继续自动索引。

搜索先给出已索引的结果；没有已索引候选时先检查最多 12 张。其余候选可以边显示结果边更新，也可以暂停或直接换词重搜。相册语义搜索最多显示前 80 张，候选范围和未读取数量会标明。兼容的旧向量继续使用，新照片和修改过的照片才需要重新计算。以前导入的照片在首次按条件查找时补读 EXIF。

省略年份时使用今年，使用设备当地时区。地点使用约 2.52 MB 的 GeoNames 城市表，在城市中心附近匹配 GPS；更具体的地名可匹配导入文件里的同名地点标签。没有相应元数据的照片无法命中对应筛选。相册中仅存在于 iCloud 的图像会显示为未在本机或跳过相似度计算。

难拆的找图条件使用 `Qwen/Qwen2.5-0.5B-Instruct`（固定 revision `7ae557604adf67be50417f59c2c2f167def9a775`、Apache-2.0）。原权重 988,097,824 B，自行转换的 INT4 Core ML 资源 287,142,393 B，随 App 安装。Swift 持有本次推理的 KV 缓存，校验原话里的时间、地点后再实际筛选。本模块不依赖 Apple Intelligence 或网络推理。运行验收和内存、耗时记在本机生成的模型报告中。

```sh
python3 scripts/prepare_photo_query.py
.venv-convert/bin/python scripts/convert_photo_query.py
python3 scripts/prepare_photo_places.py build/photo-query/cities15000.zip
bash scripts/verify_ios.sh
bash scripts/verify_photo_search_speed.sh # 搜图/索引调整时，单独测 144 张候选的真实相册界面
```

城市 ZIP 下载来源和 SHA 见 `Models/photo-places-source.json`。默认验收将已知日期和 GPS 的照片加入专用模拟器相册，走真实系统授权、启动索引、切页、取消配音后继续索引、重启复用、搜索和预览。只在模拟器执行。

## 默认验收

```sh
bash scripts/verify_ios.sh        # 完整模拟器运行时与界面验收
bash scripts/benchmark_speech.sh # Release：SenseVoice 与退役 Whisper INT8 的同批真人/视频对照
```

默认验收只有在必选测试通过、无跳过，并生成报告后才写入 `build/verification/latest-passed.txt`。转换和模拟器测试需错开运行；先预留至少 10 GiB 空间供 Core ML 编译缓存使用。照片语义测试使用 `build/fixtures/cats.png`、`dog.png`、`car.jpg`，其余合成回归媒体由 `prepare_test_fixtures.sh` 生成。中文、日文、英文 TTS 仅用于基础回归，不用于判断真实视频质量。

默认使用名为 `DeviceAI Background QA` 的 iOS 模拟器（iPhone 17 Pro Max）。可以通过 `DEVICEAI_SIMULATOR_ID` 指定其他 iOS 模拟器。旧模拟器安装服务卡住后被保留，媒体和项目继续保存在其中。`prepare_runtime_models.py` 将项目内 SDXL 资源按既有安装清单校验并硬链接到 `build/RuntimeModels`，供本地验收使用。

## 后台任务与恢复

build 7 为字幕、翻译、搜图、轻量贴纸和软件叠加字幕视频导出申请 iOS 26 持续后台任务。只有系统实际授予执行权后，界面才提示可切后台并允许自动锁屏。旧系统或请求被拒绝时使用 UIKit 有限执行时间；到期协作取消并保留已完成内容。后台授权和实际执行时长需在实体手机验证，模拟器不提供真实持续后台调度。

这些 App 任务采用已验证的 CPU 路径，包含前台阶段；翻译和搜图此前的 Neural Engine 路径仍保留为其他调用的默认设置，但不用于后台可续任务。CPU 策略可能影响实体手机耗时，本项目暂未测量该差异。大型 SDXL 和暂缓的通用 LLM 仍要求前台；进入后台时停止，SDXL 的提示词、负面提示词、步数、种子和模式会保存，可在生图页重新生成。贴纸进程被终止后也重新生成，不恢复去噪中间状态。

字幕按固定 480000 个 16 kHz PCM 帧（最后一块可不足）识别，处理完一个块后原子保存。AVAudioFile 短读取会通过有界暂存缓冲填满，确保重启时分段一致。断点绑定源文件 SHA-256、语言、模型 revision、解码版本和任务 ID；中断不覆盖旧完整字幕，完成提交后才清理。续算会重新提取音轨，但跳过已保存块的网络推理。翻译按条、照片索引按张保存。识别及其自动翻译使用同一份后台授权。

默认验收包含 6 项后台调度状态/过期/迟到回调测试，以及真实 Core ML 断点重启与完整重跑的文字、时间轴对照、识别后翻译授权复用、SDXL 参数恢复。另有回主屏两秒再返回完成贴纸的 UI 用例。模拟器调度器测试不等于实体 iOS 已授予长时间后台执行。

真人质量样本来自固定版本的 Google FLEURS，各语言 3 条；脚本保存原始参考文本、来源、许可和 SHA-256。另使用 Wikimedia Commons 日文动画广告、中文会议及 Blender 英文 Sintel 预告片。没有逐字参考的视频只作定性检查。准备方法见 `scripts/prepare_quality_fixtures.py`、`scripts/prepare_video_fixtures.py`。

若 `Models/sensevoice-small-int8/conversion.json` 存在，语音基准还会自动检查并测试 SenseVoiceSmall 快速引擎：同一批 9 条真人录音、3 段视频，以及自动语种/指定语种对照。实际引擎位于 `Sources/Core/SenseVoiceEngine.swift`，测试直接调用这份发布实现；239 MB 模型随安装包安装，Whisper INT8 仅保留为开发测试的历史对照，不随包。原生前处理和 CTC 解码须匹配全部九条原模型转换参考；快速模式当前私测门槛为每语种按句平均 CER 不超过 10%、单条不超过 25%，小样本通过不代表总体准确率。快速模式采用 CTC 时间戳、按整词/标点分段，补显示时长并消除重叠；仍不等价于 Whisper 逐词强制对齐，专名或同步精度要求高时需在字幕编辑页校对。

重建候选使用固定版本原始权重和源代码：

```sh
uv pip install --python .venv-convert/bin/python -r scripts/requirements-convert.txt
bash scripts/prepare_sensevoice.sh
.venv-convert/bin/python scripts/convert_sensevoice.py
bash scripts/benchmark_speech.sh
```

前处理使用可转换为 Core ML 的确定性 Kaldi fbank（FP32），LFR/CMVN、CTC 解码在 Swift 完成；识别网络 INT8 权重 / FP32 计算（原权重部分激活超过 FP16 数值范围，因此舍弃全 FP16 转换）。转换脚本只提取固定上游源码的编码器类、移除注册装饰器，严格加载全部原 checkpoint 参数；中/日/英全部九条真人录音分别检查前处理、FP32 与 INT8 输出，共 27 组探针；原生解码同时拒绝非有限 logits。原始权重校验值和转换结果保存在候选 `conversion.json`，大体积原始缓存与中间包可在数值检查通过后清理，重新转换时按固定 revision 下载。暂缓的 LLM 和已完成的 SDXL 转换环境可由各自 requirements 文件重建；手机运行和模拟器验收不依赖这两个 Python 环境。

`scripts/model_report.py` 根据转换清单和测试日志，在本机生成 `reports/deviceai-model-report.html`，记录模型、来源、体积、内存、耗时和测试结果。报告、运行日志和发布记录保存在本机。模拟器的 Mac CPU / 内存测量不能作为 iPhone 性能；默认 SDXL 只跑 1 步兼容性检查，不能代表画质。

## 模型与转换

轻量生图使用 `Pinhole-M`，完整转换资源位于 `Models/pinhole-m-fp16`，实测约 199.63 MB，随 App 内置。生图页默认“轻量贴纸”，适合 256×256 的简单贴纸、图标、像素画；原始样例已有模糊和变形，不适合照片、复杂场景、人物或文字。保留 SDXL 通用生图模式。尚未通过 iPhone 5 秒验收。来源、限制与口径见 `reports/image-generation-candidates.json` 和 HTML 报告。App 显示从点击到图片保存完成的耗时，包含中文提示词的本地翻译；不包含 SwiftUI 后续显示调度。连续生成保留加载，切换 AI 任务时释放；进入后台或收到内存警告时仅释放闲置模型。

```sh
python3 scripts/prepare_pinhole_research.py  # 固定原始权重、代码及组件，逐文件 SHA-256
uv pip install --python .venv-convert/bin/python --target build/image-research/python-deps --no-deps diffusers==0.30.2 psutil==7.2.2
PYTHONPATH=build/image-research/python-deps .venv-convert/bin/python scripts/benchmark_pinhole_source.py --device cpu
# 更新原生固定对照素材时才运行（默认验收直接使用保存的素材）
.venv-convert/bin/python scripts/export_pinhole_fixtures.py
PYTHONPATH=build/image-research/python-deps .venv-convert/bin/python scripts/convert_pinhole.py
python3 scripts/promote_pinhole.py
PYTHONPATH=build/image-research/python-deps .venv-convert/bin/python scripts/benchmark_pinhole_coreml.py
```

默认 `bash scripts/verify_ios.sh` 包含 11 条原始分词对照、3 张原始输出的 PSNR ≥30 dB、连续 10 次确定性、取消与恢复、中文提示词和重启持久化，以及真实 UI 生图流程。转换和模型测试顺序运行。转换包含 20 组组件数值探针；独立 Core ML 基准还要求三张输出与固定原始链路 PSNR 至少 30 dB，正式计时不包含这些比对，记录首次推理、后续 10 次平均 / P95、进程 RSS。Core ML 基准中的模型和 OS 文件缓存已经存在；其初始化阶段只计模型句柄和空提示词，分词器已提前创建。不能将其作为新装 App 的冷启动或手机表现。PNG 生成时间也不包含 Swift UI 显示。

所有模型从 Hugging Face 原始权重自行转换。`Models/**/conversion.json` 保存固定版本、精度、数值检查与逐文件 SHA-256。SDXL 的已安装平铺布局清单为 `Models/sdxl-base/installed-conversion.json`，转换资源位于其 `Resources` 子目录；暂缓并清理的模型清单归档在 `reports/archived-models`。

| 用途 | 原始模型 | Core ML 资源体积与交付 |
| --- | --- | --- |
| 快速字幕 | `FunAudioLLM/SenseVoiceSmall` | INT8 权重 / FP32 计算，约 239 MB，随包 |
| 历史精确字幕对照 | `openai/whisper-large-v3-turbo` | 已从 App 移除；826 MB 开发对照不随包 |
| 字幕翻译 | `alirezamsh/small100` | INT8，编码器 + 浅层解码器 + 共享词表，约 352 MB，随包 |
| 中文搜图 | `OFA-Sys/chinese-clip-vit-base-patch16` | INT8 双编码器，实测 189.05 MB，随包 |
| 搜图条件解析 | `Qwen/Qwen2.5-0.5B-Instruct` | INT4 Core ML，实测 287.14 MB，随包 |
| 文字配音 | `hexgrad/Kokoro-82M-v1.1-zh` | 自转 Core ML，FP32 前端 / FP16 解码器，实测 220.36 MB，三种预设音色，随包 |
| 轻量贴纸 | `nuhmanpk/pinhole-m` | FP16 Core ML，约 200 MB，256×256，随包 |
| 通用生图 | `stabilityai/stable-diffusion-xl-base-1.0` | INT8 文本编码器 / UNet，FP32 VAE，约 3.70 GB，苹果公网按需下载 |
| 通用大语言模型 | `Qwen/Qwen3-4B-Instruct-2507` | 暂缓，不在本次分发范围 |

旧 Whisper small、Turbo FP16 和 H/14 搜图权重已清理，历史质量结果、转换清单与校验值保留在 `reports/archived-models`。当前语音基准只保留 `Models/openai_whisper-large-v3-turbo-int8` 为历史对照，不进入 App。旧 H/14 仍有 build 5 签名归档备份；本轮清理明细见 `build/compact-model-cleanup.json`。

历史真人对照中，Turbo INT8 与 FP16 在 9 条样本上的 CER 一致，显著优于 small；这不是总体准确率保证。历史 Whisper 引擎加载原模型的 `generation_config.json`，启用非语音符号抑制。旧速度专项记录了两轮无字幕缓存识别、首条字幕、RTF 和内存；当前精简基准比较 SenseVoice 与 Whisper INT8 的同批真实输入，并记录 SenseVoice 冷/热加载、自动/指定语种差异。模拟器 CPU 数据不能作为 iPhone 的速度。

```sh
bash scripts/setup_conversion.sh
# 使用 download_weights.py 下载脚本中固定 revision 的原始 checkpoint，然后转换：
.venv-convert/bin/python scripts/convert_whisper.py --model-version openai/whisper-large-v3-turbo --output-dir build/speech-conversion --int8
.venv-convert/bin/python scripts/finish_whisper.py openai/whisper-large-v3-turbo --int8 --source build/speech-conversion/openai_whisper-large-v3-turbo --destination Models/openai_whisper-large-v3-turbo-int8
.venv-convert/bin/python scripts/convert_small100.py
.venv-convert/bin/python scripts/validate_small100.py
.venv-convert/bin/python scripts/convert_chinese_clip_base.py
.venv-sdxl/bin/python scripts/convert_sdxl.py --low-disk
```

SMaLL-100 使用原始 SentencePiece 切分并映射词表 ID，Swift 与原始分词结果有固定回归样本。小模型仍可能误译或漏译；字幕术语修正是有限词表规则，原始模型输出保存在转换清单中。

## 构建与 TestFlight

真机签名从本机的 `Config/Signing.local.xcconfig` 读取。填入 `DEVICEAI_DEVELOPMENT_TEAM` 指定 Apple 开发团队。TestFlight 签包还需设置 `DEVICEAI_TESTFLIGHT_APP_PROFILE` 和 `DEVICEAI_TESTFLIGHT_DOWNLOADER_PROFILE`。

```sh
bash scripts/build_ios.sh         # 模拟器 App
bash scripts/build_device.sh      # 开发签名真机 App / IPA
python3 scripts/install_iphone.py # 安装到已配对设备
```

`bundle_speech_model.py` 校验模型完整性并生成安装包资源目录。生产下载使用 Background Assets 和 `AssetDownloader` 扩展，资源包标识为 `sdxl-base`。搜图所需的小型语言模型随包，通用文字整理模型暂缓发布。开发期旧的本地服务脚本不参与产品构建或默认流程。

发布前必须通过上述默认验收和相关真人质量检查。TestFlight 是否可安装，以 App Store Connect 的处理、Beta 审核及测试组状态为准；本地归档或上传完成不等于测试账号已经可用。

归档后运行 `python3 scripts/validate_testflight_archive.py --archive <归档路径> --build <构建号> --output <归档校验JSON路径>`，校验签名、扩展和内置模型的完整性并记录源码校验值。导出后运行 `python3 scripts/validate_testflight_ipa.py --ipa <导出的IPA路径> --archive-validation <归档校验JSON路径>`。它检查归档与验收源码、必选测试无失败或跳过、版本号及每个内置模型的完整 SHA-256，写入 `reports/package-validation.json`，再由 `model_report.py` 更新 HTML 中的实测安装包体积。

第三方许可位于 `Resources/Licenses` 与 `Vendor/StableDiffusion/LICENSE.md`。模型转换不改变原始许可。

TestFlight 发布前的固定顺序：`bash scripts/verify_ios.sh`（包含本地模型、自然语言找图和后台往返）、相关 `bash scripts/benchmark_speech.sh`、归档、导出、`python3 scripts/validate_testflight_ipa.py --ipa <路径> --archive-validation <归档清单>`、上传、核实 Apple VALID / Beta APPROVED / 指定私测组与测试员权限。避免 IPA 导出和模型编译并行占用临时磁盘。build 5 额外复查 SDXL 1 步兼容性，结果与内存时间保存在 `reports/build5-sdxl-recheck.json`，不作为画质评价。

已压缩保存较早的 xcresult 到原目录内的 `.xcresult.zip`，解压即可恢复；最新默认验收和语音质量验收仍保留原始 xcresult。转换后的旧 Whisper 比较权重只保留 `reports/archived-models` 清单和既有质量结果。Pinhole 原始大文件下载缓存已清理，固定来源、校验值及完整转换模型保留；重新转换前先运行 `scripts/prepare_pinhole_research.py`。

本轮 `benchmark_speech.sh` 固定比较当前 SenseVoice 与退役 Whisper INT8：同一组中日英 9 条真人录音 + 3 段真实视频，保留原始识别和显示字幕；不再下载已经退役的 Whisper small / Turbo FP16。只移除 App 中的精确字幕，历史对照结果与原始转换清单仍保留。搜图缓存以模型 revision 标识，旧向量会失效重建，原照片保留。

## 文字配音

“配音”页支持输入 1～2000 字、从已有字幕导入原文或中文译文、选择中文女声 / 中文男声 / 英文女声、调整语速、播放 / 拖动与导出 24 kHz 单声道 PCM16 WAV。音频和文字记录保存在 Application Support/DeviceAI/Speech；内容、音色、语速和流水线版本共同决定缓存键，重启后复用同一配音。字幕导入用于朗读，不做视频音轨替换或时间轴自动配音。

CPU Core ML 推理接入与字幕相同的后台申请；系统拒绝或结束后台时间时协作取消，不提交半截 WAV，文字草稿保留。音频播放在页面离开时停止，不采用静音音频保活。

中文使用离线 pypinyin 词组词典、数字 / 日期规范化、变调与 Bopomofo 映射。英文使用 MisakiSwift 衍生词典和拼读回退，未引入另一个神经 G2P 模型。多音字、陌生专名、儿化和长句韵律仍需试听核对；ASR 回识别只检查可懂度，不等于真人盲听评分。第三方固定版本、许可与更改说明保存在 Vendor/DeviceAIPhonemizers。

复现步骤（转换与模拟器推理顺序执行）：

```sh
uv pip install --python .venv-convert/bin/python kokoro==0.9.4 'misaki[en,zh]' pypinyin-dict psutil
HF_HUB_DISABLE_XET=1 HF_HUB_DOWNLOAD_TIMEOUT=60 .venv-convert/bin/python scripts/prepare_tts_sources.py
swift build --package-path Vendor/DeviceAIPhonemizers --product tts-phonemes
.venv-convert/bin/python scripts/convert_kokoro.py
.venv-convert/bin/python scripts/benchmark_tts_sources.py
bash scripts/verify_ios.sh
bash scripts/benchmark_speech.sh
```

重新导出发音词典时，先用 `convert_kokoro.py` 中的 `export_dictionary()` 生成资源，再构建命令行分词工具；正常仓库已包含固定的 1.96 MB 词典。默认验收必须实际运行三项 TTS 运行测试及配音播放 / 重启历史 UI 流程；不允许缺模型时跳过。报告将首个引擎加载、缓存已暖的新引擎加载、真实推理和已保存音频缓存读取分开记录。
