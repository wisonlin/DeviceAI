"""Build the checked-in HTML report from manifests and measured test output."""
import argparse, datetime, hashlib, html, json, platform, re, subprocess
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--run', type=Path)
parser.add_argument('--quality-log', type=Path)
args = parser.parse_args()
OUT = ROOT / 'reports'
OUT.mkdir(exist_ok=True)
state_path = OUT / 'measurements.json'
state = json.loads(state_path.read_text()) if state_path.exists() else dict(runs=[], metrics=[])
state['host'] = dict(platform=platform.platform(), chip=subprocess.check_output(['sysctl','-n','machdep.cpu.brand_string'],text=True).strip(),
    memoryBytes=int(subprocess.check_output(['sysctl','-n','hw.memsize'],text=True).strip()))

def collect(log, label):
    for line in log.read_text(errors='replace').splitlines():
        if 'DEVICEAI_METRICS: ' not in line: continue
        try: record = json.loads(line.split('DEVICEAI_METRICS: ', 1)[1])
        except json.JSONDecodeError: continue
        record['run'] = label
        state['metrics'].append(record)

if args.run:
    run = args.run.resolve()
    state['metrics'] = [m for m in state['metrics'] if m.get('run') != str(run.relative_to(ROOT))]
    summaries = {}
    for suite in ['runtime', 'ui']:
        summary = json.loads((run / (suite + '-summary.json')).read_text())
        assert summary.get('failedTests', 0) == 0 and summary.get('passedTests', 0) > 0, summary
        assert summary.get('skippedTests', 0) == 0, 'Required suites must not skip tests'
        summaries[suite] = summary
        collect(run / (suite + '.log'), str(run.relative_to(ROOT)))
    state['runs'] = [r for r in state['runs'] if r['path'] != str(run.relative_to(ROOT))]
    sources = {}
    for base in ['Sources', 'Tests', 'UITests', 'Vendor/DeviceAIPhonemizers']:
        for path in (ROOT / base).rglob('*.swift'):
            if '.build' in path.parts: continue
            sources[str(path.relative_to(ROOT))] = hashlib.sha256(path.read_bytes()).hexdigest()
    issues=[]
    if 'No space left on device' in (run/'runtime.log').read_text(errors='replace'):
        issues.append('SDXL Core ML BNNS 编译出现磁盘预分配空间不足告警；功能生成仍通过。该轮 SDXL 耗时受影响，不能当作正常性能。导出已移到模型验收之后，并单独补测 SDXL。')
    state['runs'].append(dict(path=str(run.relative_to(ROOT)), summaries=summaries, sourceSHA256=sources, environmentIssues=issues))
if args.quality_log:
    log = args.quality_log.resolve()
    state['metrics'] = [m for m in state['metrics'] if m.get('run') != str(log.relative_to(ROOT))]
    assert '** TEST SUCCEEDED **' in log.read_text(errors='replace'), 'Benchmark run must complete successfully'
    collect(log, str(log.relative_to(ROOT)))
    completed = [m for m in state['metrics'] if m.get('run') == str(log.relative_to(ROOT)) and m.get('phase') == 'inference' and 'characterErrorRate' in m]
    profile_file=log.parent/'benchmark-profile.json'
    compact_profile=profile_file.exists() and json.loads(profile_file.read_text()).get('profile')=='compact-shipping'
    if compact_profile:
        summary=json.loads((log.parent/'summary.json').read_text())
        assert summary['passedTests']==2 and summary['failedTests']==0 and summary['skippedTests']==0
        current=[m for m in state['metrics'] if m['run']==str(log.relative_to(ROOT))]
        for language in ['zh','ja','en']:
            baseline=[m for m in completed if m['model']=='Whisper Turbo INT8' and m['language']==language]
            candidate=[m for m in current if m['model']=='SenseVoiceSmall INT8' and m.get('phase')=='candidate-inference' and m['language']==language]
            assert len(baseline)==3 and len(candidate)==3
            assert max(m['characterErrorRate'] for m in candidate)<=.25
            assert sum(m['characterErrorRate'] for m in candidate)/3<=.10
            assert all(m['output'].strip() and m['captionOutput'].strip() for m in candidate)
        assert len([m for m in current if m.get('phase')=='candidate-video-inference'])==3
        assert len([m for m in current if m.get('phase')=='video-inference'])==3
        assert len([m for m in current if m.get('phase')=='candidate-language-control'])==6
        assert {m['phase'] for m in current if m.get('phase','').endswith('-load') and m['model']=='SenseVoiceSmall INT8'}=={'candidate-cold-load','candidate-warm-load'}
        state['finalQualityRun']=dict(path=str(log.parent.relative_to(ROOT)),summary=summary,profile='compact-shipping')
    else:
        for language in ['zh','ja','en']:
            means = {}
            for name in ['Whisper Turbo FP16','Whisper Turbo INT8']:
                values = [m['characterErrorRate'] for m in completed if m['model']==name and m['language']==language]
                assert len(values)==3, 'All pinned samples must complete'
                means[name] = sum(values)/len(values)
            assert means['Whisper Turbo INT8'] <= 0.20, 'Selected model quality floor failed'
            assert means['Whisper Turbo INT8'] <= means['Whisper Turbo FP16'] + 0.03, 'INT8 quality regression'
        summary_file=log.parent/'summary.json'
        if summary_file.exists():
            summary=json.loads(summary_file.read_text())
            assert summary['passedTests'] >= 3 and summary['failedTests'] == 0 and summary['skippedTests'] == 0
            performance=[m for m in state['metrics'] if m['run']==str(log.relative_to(ROOT)) and m.get('phase','').startswith('performance-')]
            assert {m['phase'] for m in performance} == {'performance-cold-load','performance-warm-load','performance-inference'}
            timings=[m for m in performance if m['phase']=='performance-inference']
            assert len(timings)==6 and {m['pass'] for m in timings}=={1,2}, 'Two real inference passes are required'
            assert all(m['buildConfiguration']=='Release' and m['audioDurationSeconds']>0 and m['realTimeFactor']>0 and m['firstCaptionSeconds']>0 for m in timings)
            if (log.parent/'candidate-integrity.log').exists():
                candidate=[m for m in state['metrics'] if m['run']==str(log.relative_to(ROOT)) and m['model']=='SenseVoiceSmall INT8']
                assert summary['passedTests']>=4
                assert len([m for m in candidate if m['phase']=='candidate-inference'])==9
                for language in ['zh','ja','en']:
                    rates=[m['characterErrorRate'] for m in candidate if m['phase']=='candidate-inference' and m['language']==language]
                    assert len(rates)==3 and max(rates)<=0.25 and sum(rates)/3<=0.10, 'Fast mode quality floor failed'
                assert len([m for m in candidate if m['phase']=='candidate-video-inference'])==3
                assert len([m for m in candidate if m['phase']=='candidate-language-control'])==6
                assert {m['phase'] for m in candidate if m['phase'].endswith('-load')}=={'candidate-cold-load','candidate-warm-load'}
            state['finalQualityRun']=dict(path=str(log.parent.relative_to(ROOT)),summary=summary)
state_path.write_text(json.dumps(state, ensure_ascii=False, indent=2))

sizes_file = ROOT / 'Models/original-sizes.json'
sizes = json.loads(sizes_file.read_text()) if sizes_file.exists() else {}
photo_query_manifest_path = ROOT / 'Models/qwen25-photo-query-int4/conversion.json'
photo_query_manifest = json.loads(photo_query_manifest_path.read_text()) if photo_query_manifest_path.is_file() else None
if photo_query_manifest:
    files = photo_query_manifest['originalFiles']
    sizes[photo_query_manifest['originalRepository']] = dict(bytes=files['model.safetensors']['bytes'], files=files)
model_specs = [('历史精确字幕（已从 App 移除）', 'openai_whisper-large-v3-turbo-int8', False), ('语音对照：small INT8', 'openai_whisper-small', False),
    ('语音对照：Turbo FP16', 'openai_whisper-large-v3-turbo', False), ('快速语音字幕', 'sensevoice-small-int8', True),
    ('本地翻译', 'small100', True), ('文字配音', 'kokoro-82m-zh', True), ('历史大搜图模型（已移除）', 'chinese-clip-h14', False), ('中文搜图', 'chinese-clip-b16-int8', True), ('轻量贴纸', 'pinhole-m-fp16', True), ('通用生图', 'sdxl-base', False),
    ('找图条件解析', 'qwen25-photo-query-int4', True), ('通用大语言模型（暂缓）', 'qwen3-4b-instruct', False)]
models = []
for role, name, bundled in model_specs:
    file = ROOT / 'Models' / name / 'conversion.json'
    if not file.exists(): file = ROOT / 'Models/Benchmarks' / name / 'conversion.json'
    if not file.exists(): file = ROOT / 'reports/archived-models' / name / 'conversion.json'
    if not file.exists() and name=='sdxl-base': file = ROOT / 'Models/sdxl-base/installed-conversion.json'
    if not file.exists(): continue
    manifest = json.loads(file.read_text())
    count = sum(a['bytes'] for a in manifest['files'].values())
    repo = manifest['originalRepository']
    models.append(dict(role=role, name=name, bundled=bundled, assetBytes=count, archived='archived-models' in str(file),
        manifestBytes=file.stat().st_size, sourceBytes=sizes.get(repo, {}).get('bytes'),
        source=repo, revision=manifest['originalRevision'], precision=manifest.get('precision', '见转换清单'),
        validation=manifest.get('validation', manifest.get('quantizationValidation')), format='Core ML .mlmodelc + 本地 tokenizer',
        originalFormat=' / '.join(sorted({Path(p).suffix for p in sizes.get(repo,{}).get('files',{})})) or '本轮未读取原始文件'))
state['models'] = models
state_path.write_text(json.dumps(state, ensure_ascii=False, indent=2))

def e(value): return html.escape(str(value))
def byte(value): return '未测量' if value is None else f'{value / 1e6:,.2f} MB'
def table(headers, rows):
    return '<div class="scroll"><table><thead><tr>' + ''.join('<th>'+e(h)+'</th>' for h in headers) + '</tr></thead><tbody>' + ''.join('<tr>'+''.join('<td>'+str(c)+'</td>' for c in row)+'</tr>' for row in rows) + '</tbody></table></div>'

body = '<h1>随身 AI · 模型与测试报告</h1><p class="meta">主机记录的生成时间 '+e(datetime.datetime.now().astimezone().isoformat(timespec='seconds'))+'</p>'
body += '<p class="note">本页只记录实际数据。模拟器使用 Mac 的 CPU、内存和磁盘缓存，不能当作 iPhone 17 Pro Max 的性能。未记录的实机指标均为未测量。报告不会用合成语音测试代替真实视频质量评估。</p>'
for run in state['runs']:
    for issue in run.get('environmentIssues',[]):
        body += '<p class="note">'+e(run['path'])+'：'+e(issue)+'</p>'
extra=OUT/'build5-sdxl-recheck.json'
if extra.exists():
    record=json.loads(extra.read_text())
    body += '<p class="note">SDXL 补充检查：'+e(record['state'])+'；'+e(record['detail'])+'</p>'
    body += table(['SDXL 补查组件','阶段','耗时','RSS 开始','RSS 结束','RSS 峰值'],[[e(m['model']),e(m['phase']),f"{m['seconds']:.3f} s",byte(m.get('residentBaselineBytes')),byte(m.get('residentEndBytes')),byte(m.get('residentPeakBytes'))] for m in record['metrics']])
body += '<p>测量主机：'+e(state['host']['chip'])+' / '+byte(state['host']['memoryBytes'])+' RAM / '+e(state['host']['platform'])+'。模拟器的设备型号与系统版本保存在每次 xcresult 的 summary 中。</p>'
if photo_query_manifest:
    places = json.loads((ROOT/'Models/photo-places-source.json').read_text())
    query_metrics = [m for m in state['metrics'] if m.get('phase','').startswith('photo-query-')]
    run_path = query_metrics[-1]['run'] if query_metrics else None
    query_metrics = [m for m in query_metrics if m['run'] == run_path]
    model = photo_query_manifest
    probes = [m for m in query_metrics if 'inputTokens' in m]
    previous_query = next((m for m in reversed(state['metrics'])
                           if m.get('phase') == 'photo-query-end-to-end' and m.get('model') == 'Qwen2.5 0.5B + Chinese-CLIP'), None)
    speed = None
    speed_marker = ROOT/'build/photo-search-speed/latest-passed.txt'
    speed_logs = [(run_path, 'ui.log')] if run_path else []
    if speed_marker.is_file(): speed_logs.append((speed_marker.read_text().strip(), 'speed.log'))
    for speed_run, log_name in speed_logs:
        speed_log = ROOT/speed_run/log_name
        if speed_log.is_file():
            raw_speed = re.search(r'DEVICEAI_PHOTO_SPEED: (\{[^\n]+\})', speed_log.read_text(errors='replace'))
            if raw_speed:
                speed = dict(verification=speed_run, **json.loads(raw_speed[1]))
                break
    album_lifecycle = None
    if run_path and (ROOT/run_path/'ui.log').is_file():
        lifecycle_log = (ROOT/run_path/'ui.log').read_text(errors='replace')
        raw_lifecycle = re.search(r'DEVICEAI_ALBUM_LIFECYCLE: (\{[^\n]+\})', lifecycle_log)
        if raw_lifecycle:
            album_lifecycle = dict(verification=run_path, **json.loads(raw_lifecycle[1]))
    query_info = dict(model=model['originalRepository'], originalRevision=model['originalRevision'],
                      originalWeightBytes=model['originalFiles']['model.safetensors']['bytes'],
                      sourceDownloadBytes=sum(f['bytes'] for f in model['originalFiles'].values()),
                      bundleModelBytes=sum(f['bytes'] for f in model['files'].values()),
                      runtimeModelDownloadBytes=0, placeCatalog=places, format=model['format'],
                      precision=model['precision'], verification=run_path, simulatorMetrics=query_metrics,
                      originalAndConvertedProbeOutputs=model['validation'], physicalDeviceMeasurements=None,
                      priorEndToEndBaseline=previous_query, largeAlbumUI=speed, albumLifecycle=album_lifecycle,
                      modelUsage=dict(statisticalScope='measured native decoder probes in the latest simulator suite',
                                      successfulLocalDecoderCalls=len(probes),
                                      localInputTokens=sum(m['inputTokens'] for m in probes),
                                      localOutputTokens=sum(m['outputTokens'] for m in probes),
                                      externalModelRequests=0, externalProviderTokens=0,
                                      usedPersonalCredentials=False, codexExactTokens=None))
    (OUT/'photo-query-evaluation.json').write_text(json.dumps(query_info, ensure_ascii=False, indent=2)+'\n')
    body += '<h2 id="photo-query">自然语言找图</h2>'
    body += '<p>用一句话输入拍摄日期、地点和画面。先按拍摄时间与 GPS 或文件内地点标签筛选，再用已有 Chinese-CLIP 排序。用户可直接修改这三个条件。支持 App 已添加的照片和 iOS 授权的系统相册。只在本机读图和推理。</p>'
    body += '<p>参考项目内 PhotoSearcher 的 Finder / Indexer：用预热的文本编码器对本地照片索引排名，不在每次搜索时重新分析全库。明确的日期和城市由 Swift 本地提取，纯画面描述直接交给 CLIP；复杂描述保留 Qwen 回退。App 启动后为已授权的系统相册补索引，App 内切页不停止；实际执行其他推理时让出算力，结束后续跑。搜索先用已有向量；冷索引最多先处理 12 张，后续可边显示边补。结果限前 80 张并标出实际候选范围。相册索引迁移复用兼容的旧向量。</p>'
    if album_lifecycle:
        body += '<p>系统相册启动回归：打开 App 后仍在视频首页时已保存 '+str(album_lifecycle['indexedAtLaunch'])+' 张；切换到配音页面后，同一轮索引已保存 '+str(album_lifecycle['indexedOnAnotherTab'])+' 张；取消配音后继续到 '+str(album_lifecycle['indexedAfterCancellation'])+' 张；再次打开 App 从磁盘复用全部 '+str(album_lifecycle['indexedAfterRelaunch'])+' 张。另核对初次启动未主动弹权限，手动搜索授权后才启动。此用例在每张写入后人为等待 '+str(album_lifecycle['pacingMilliseconds'])+' ms 以观察切页，耗时只作流程证据。'+(' 测试实际调用本机 Chinese-CLIP，索引和相似度计算没有语言模型 token，未使用个人账号或外部模型 API。')+'</p>'
    if previous_query and (new_query := next((m for m in query_metrics if m.get('phase') == 'photo-query-end-to-end'), None)):
        body += '<p>同一批 5 张导入照片、相同日期与 GPS 筛出 2 张，小狗排名第 1。上个构建的模拟器整次耗时 '+f"{previous_query['seconds']:.3f} s"+'，本次 '+f"{new_query['seconds']:.3f} s"+'，均使用已存在的 Core ML 编译缓存，含本次模型加载、筛选和编码。</p>'
    if speed:
        body += '<p>另测系统相册 '+str(speed['candidateCount'])+' 张日期与 GPS 符合的样例。隔离空索引首次看到结果 '+f"{speed['firstResultSeconds']:.3f} s"+'、搜索框可再次提交 '+f"{speed['searchUnlockedSeconds']:.3f} s"+'，复用已完成索引再搜 '+f"{speed['cachedRepeatSeconds']:.3f} s"+'。XCUITest 从点击到检测到结果，包含界面动作和查询等待，不是纯推理；'+('包含相册授权提示。' if speed['permissionPromptIncluded'] else '已经授权相册。')+' 本测试验证补索引期间可改日期重新搜，旧任务不会混入新结果。<code>'+e(speed['verification'])+'</code></p>'
        if (OUT/'assets/photo-search-speed-simulator.png').is_file():
            body += '<p><a href="assets/photo-search-speed-simulator.png">查看首批结果与补索引进度的模拟器截图</a>。144 张样例由三张图重复构造，时间与坐标已知；主要验证索引规模和操作流，不估算真实图库的相关度。</p>'
    if (OUT/'assets/photo-query-simulator.png').is_file():
        body += '<p>系统相册的模拟器界面只保留 4 张样例中同日期、同城市的 2 张照片，小狗排在前面。<a href="assets/photo-query-simulator.png">查看运行截图</a></p>'
    body += '<p>Qwen2.5 0.5B Instruct 来自 <a href="https://huggingface.co/'+e(model['originalRepository'])+'/tree/'+e(model['originalRevision'])+'">Hugging Face 固定 revision</a>。原始 BF16 权重 '+byte(query_info['originalWeightBytes'])+'，开发转换下载合计 '+byte(query_info['sourceDownloadBytes'])+'。随包 Core ML 资源 '+byte(query_info['bundleModelBytes'])+'，格式为 '+e(model['format'])+'，'+e(model['precision'])+'。运行时模型下载 0 B。<a href="../Models/qwen25-photo-query-int4/conversion.json">转换清单与校验值</a></p>'
    body += '<p>离线城市数据含 '+f"{places['cities']:,}"+' 条，开发下载 ZIP '+byte(places['downloadBytes'])+'，随包目录 '+byte(places['catalogBytes'])+'。匹配是城市中心附近的近似范围。未收录地点可以匹配导入文件内的同名地点标签。欠缺日期或 GPS 的照片可能无法满足对应条件，云端尚未下载的相册照片可能无法排序。省略年份时使用今年，日期按设备时区计算。<a href="https://www.geonames.org/export/">GeoNames 数据与来源</a></p>'
    body += '<p>0.5B 模型偶尔会改写日期或把画面词误认成地点。App 核对原话、校验日期并展示可修改的条件。<a href="photo-query-evaluation.json">原始输出、筛选结果与测量记录</a></p>'
    if query_metrics:
        body += '<p>以下为该轮模拟器 CPU 数据。Qwen 单独的加载、首次预测和热查询用于回退路径测试。快速解析冷读包含地点库，热读记录的是表中该批查询的总时长。整链路另计 EXIF 筛选、CLIP 模型和候选编码。重复查询复用已有模型与向量。未测量 iPhone 的性能。<code>'+e(run_path)+'</code></p>'
        body += table(['阶段','查询','解析出的日期 / 地点 / 画面','耗时','footprint 开始 / 峰值','RSS 开始 / 峰值','本地输入 / 输出 token'], [
            [e(m['phase']),e(m.get('detail','')),e(' · '.join(filter(None,[m.get('date'),m.get('place'),m.get('visual')]))),
             f"{m['seconds']:.3f} s",byte(m.get('baselineBytes'))+' / '+byte(m.get('peakBytes')),
             byte(m.get('residentBaselineBytes'))+' / '+byte(m.get('residentPeakBytes')),
             e(f"{m['inputTokens']} / {m['outputTokens']}") if 'inputTokens' in m else '—'] for m in query_metrics])
        usage = query_info['modelUsage']
        body += '<p>上述 '+str(len(probes))+' 条有计量记录的端侧模型调用合计 '+str(usage['localInputTokens'])+' 输入和 '+str(usage['localOutputTokens'])+' 输出 token。快速解析不消耗语言模型 token；CLIP 调用未逐条计量。App 测试外部模型请求和供应商 token 均为 0，无个人账号凭据。Codex 对话的精确 token 未提供。</p>'
    else:
        body += '<p>本项目的模拟器时间和内存尚待验收记录。</p>'
tts_manifest_file = ROOT/'Models/kokoro-82m-zh/conversion.json'
if tts_manifest_file.exists():
    tts_manifest=json.loads(tts_manifest_file.read_text())
    resource_folder=ROOT/'Vendor/DeviceAIPhonemizers/Sources/DeviceAIPhonemizers/Resources'
    tts_metrics=[m for m in state['metrics'] if m.get('model')=='Kokoro 82M zh']
    tts_run=tts_metrics[-1]['run'] if tts_metrics else None
    tts_metrics=[m for m in tts_metrics if m['run']==tts_run]
    tts_info=dict(model='Kokoro 82M v1.1-zh', originalRepository=tts_manifest['originalRepository'], originalRevision=tts_manifest['originalRevision'],
        sourceWeightBytes=next(f['bytes'] for f in tts_manifest['originalWeights'] if f['path'].endswith('.pth')),
        downloadedSourceBytes=sum(f['bytes'] for f in tts_manifest['originalWeights']),
        bundledModelBytes=sum(f['bytes'] for f in tts_manifest['files'].values()),
        phonemizerResourceBytes=sum(p.stat().st_size for p in resource_folder.glob('*.json')),
        precision=tts_manifest['precision'], format=tts_manifest['format'], verification=tts_run, metrics=tts_metrics,
        physicalDeviceMeasurements=None, humanListeningMOS=None,
        limitations=['Roundtrip ASR checks intelligibility, not human listening quality', 'Preset Mandarin/English voices; no voice cloning', 'Phrase dictionary cannot resolve every polyphone or proper noun', 'Imported subtitles are read aloud; no automatic video dubbing alignment'])
    release_file=OUT/'release-status.json'
    if release_file.exists():
        published=json.loads(release_file.read_text())
        if int(published.get('buildNumber','0'))>=8 and published.get('appAvailableToTester'):
            tts_info['testflightAvailability']={k:published[k] for k in ['version','buildNumber','checkedAt','appAvailableToTester']}
    (OUT/'tts-evaluation.json').write_text(json.dumps(tts_info,ensure_ascii=False,indent=2)+'\n')
    body += '<h2>文字配音：Kokoro 中文增强版</h2><p>输入文字或导入原字幕 / 中文译文，选择中文女声、中文男声或英文女声，在本地生成、播放、拖动和导出 24 kHz 单声道 PCM16 WAV。最多 2000 字，语速 0.75～1.5 倍。按内容、音色、语速和流水线版本保存缓存；重开不重复合成。导入字幕用于朗读，不自动对齐或替换视频音轨。</p>'
    body += '<p>来源：<a href="https://huggingface.co/'+e(tts_manifest['originalRepository'])+'/tree/'+e(tts_manifest['originalRevision'])+'">原始 Hugging Face 权重与固定版本</a>，本机自行转换。原始 FP32 权重 '+byte(tts_info['sourceWeightBytes'])+'；实际下载所需权重、配置、模型卡及三个音色合计 '+byte(tts_info['downloadedSourceBytes'])+'。转换后随包资源 '+byte(tts_info['bundledModelBytes'])+'，另有发音词典 '+byte(tts_info['phonemizerResourceBytes'])+'。手机首启额外下载为 0；TestFlight 包下载流量需看实际 IPA，不能用模型体积相加估算。格式：'+e(tts_info['format'])+'；精度 '+e(tts_info['precision'])+'。</p>'
    body += '<p>采用 CPU 路径以接入已实现的后台任务申请，是否继续执行由系统授权；真机后台时长与速度仍未测量。前端保留完整时长、音高与噪声预测，解码器保留原始风格归一化，不通过替换中性音高或删除风格层来通过转换。四组真实文字对应的 16 项数值检查全部通过，解码器与同输入 PyTorch 的波形 SNR 为 '+f"{min(c['snrDB'] for c in tts_manifest['validation'] if 'snrDB' in c):.2f}"+' dB 以上；这表示转换差异，不是音质评分。</p>'
    body += '<p class="note">以下全部是模拟器 / Mac CPU 数据。首个引擎加载不等于 iPhone 冷安装，后续新引擎加载使用已暖的编译 / 文件缓存。推理计时包含文字前处理与 WAV 保存；缓存读取不加载模型。ASR 回识别只作可懂度冒烟，不能证明自然度、音色偏好或所有多音字正确。尚未做真人盲听 MOS。中文词组词典、变调、数字和日期归一化仍可能误读专名、儿化和复杂数字。</p>'
    if tts_metrics:
        body += '<p>默认验收记录：'+e(tts_run)+'。</p>'
        body += table(['阶段','文字 / 音色','生成音频','实测耗时','RTF','footprint 开始 / 峰值','RSS 开始 / 峰值'],[
            [e(m['phase']),e(m.get('text',m.get('detail','')))+'<br>'+e(m.get('voice','')),
             '—' if 'audioDurationSeconds' not in m else f"{m['audioDurationSeconds']:.3f} s",f"{m['seconds']:.3f} s",
             '—' if 'realTimeFactor' not in m else f"{m['realTimeFactor']:.3f}",
             byte(m.get('baselineBytes'))+' / '+byte(m.get('peakBytes')),
             byte(m.get('residentBaselineBytes'))+' / '+byte(m.get('residentPeakBytes'))]
            for m in tts_metrics if 'seconds' in m])
        import shutil
        audio_folder=OUT/'tts-samples'; audio_folder.mkdir(exist_ok=True)
        for m in tts_metrics:
            if m.get('phase')!='tts-inference': continue
            source=Path(m['file']); target=audio_folder/('ios-'+m['voice']+'.wav')
            if not source.is_file() and re.fullmatch(r'[0-9a-f]{64}\.wav',source.name):
                # The UI runner reinstall can relocate the app data container.
                current_run=next((r for r in state['runs'] if r['path']==tts_run),None)
                if current_run:
                    simulator=current_run['summaries']['runtime']['devicesAndConfigurations'][0]['device']['deviceId']
                    query=subprocess.run(['xcrun','simctl','get_app_container',simulator,'studio.deviceai.iphone','data'],capture_output=True,text=True)
                    if query.returncode==0: source=Path(query.stdout.strip())/'Library/Application Support/DeviceAI/Speech'/source.name
            if source.is_file() and source.parent.name=='Speech': shutil.copy2(source,target)
        body += table(['输入文字','回识别结果','样音'],[[e(m['text']),e(m['recognized']),'<audio controls preload="none" src="tts-samples/ios-'+e(m['voice'])+'.wav"></audio>'] for m in tts_metrics if m.get('phase')=='tts-roundtrip'])
    comparison_file=OUT/'tts-source-comparison.json'
    if comparison_file.exists():
        comparison=json.loads(comparison_file.read_text())
        body += '<h3>两套原始权重的同句对照</h3><p>'+e(comparison['environment'])+'。同一组中文、银行 / 重庆多音字、日期金额与英文句子；使用各版本匹配的中文前处理和预设音色，因此同时比较了模型及配套前处理，音色不同，未做盲听排名。'+e(comparison['cacheCondition'])+'。</p>'
        body += table(['原始模型','加载耗时','RSS 开始','RSS 峰值'],[[e(c['name']),f"{c['load']['seconds']:.3f} s",byte(c['load']['residentBaselineBytes']),byte(c['load']['residentPeakBytes'])] for c in comparison['candidates']])
        body += table(['候选原始模型','输入','音色','音频时长','推理耗时','RTF','RSS 峰值','样音'],[
            [e(c['name']),e(m['text']),e(m['voice']),f"{m['audioDurationSeconds']:.3f} s",f"{m['seconds']:.3f} s",f"{m['realTimeFactor']:.3f}",byte(m['residentPeakBytes']),'<audio controls preload="none" src="'+e(Path(m['output']).relative_to('reports'))+'"></audio>']
            for c in comparison['candidates'] for m in c['runs']])
    body += '<p>其他候选仅做来源与适配筛选，尚未跑测：<a href="https://huggingface.co/KittenML/kitten-tts-mini-0.8">KittenTTS Mini 0.8</a> 官方 ONNX 文件约 78 MB，但当前不提供本项目需要的中文路线；<a href="https://huggingface.co/kyutai/pocket-tts">Pocket TTS</a> 官方列出的六种语言不含中文，暂不接入。不能把这些官方数据写成本站实测。</p>'
    body += table(['较新候选（尚未下载跑测）','官方文件 / 适配情况','当前取舍'],[
        ['<a href="https://huggingface.co/Supertone/supertonic-3/tree/3cadd1ee6394adea1bd021217a0e650ede09a323">Supertonic 3</a>','四个公开 ONNX 权重合计 398,075,273 字节；官方语言表含日文和英文，但不含中文。','不用于此次中文配音；没有将官方速度宣传记为实测。'],
        ['<a href="https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/tree/85e237c12c027371202489a0ec509ded67b5e4b5">Qwen3-TTS 0.6B CustomVoice</a>','原始主权重 1,811,626,576 字节，另需音频 tokenizer 682,293,092 字节，支持中日英等语言。','暂不把约 2.49 GB 原始权重加入安装包；尚未转换或测量手机耗时。'],
        ['<a href="https://github.com/KittenML/KittenTTS">Kitten-TTS 2</a>','区别于 0.8 小模型，新版支持中文；官方称量化语言模型 492 MB，音频解码器等另计。','未完成 Core ML 转换与 iPhone 验证；不能把单个量化权重当成完整可运行体积。']])
compact_file=OUT/'compact-build6.json'
if compact_file.exists():
    compact=json.loads(compact_file.read_text())
    body += '<h2>主包缩减：移除精确字幕，改用 ViT-B/16 中文搜图</h2><p>当前源码已移除 Whisper 精确字幕入口和打包项，字幕统一使用 SenseVoice。旧字幕、译文和视频保留。中文搜图从固定 Hugging Face 原始 ViT-B/16 权重自行转换，使用 INT8 权重与 FP16 计算；模型变化后保留照片并重建旧图像特征，避免混用向量。发布状态以苹果交付记录为准。</p>'
    body += table(['项目','旧内置资源','新内置资源'],[['Whisper 精确字幕',byte(compact['removedModelBytes']),'0 MB / 已移除'],['中文搜图',byte(compact['search']['beforeBytes']),byte(compact['search']['afterBytes'])],['全部内置模型合计',byte(sum(compact['beforeModels'].values())),byte(sum(compact['afterModels'].values()))]])
    body += '<p>新搜图原始模型 '+e(compact['search']['sourceRepository'])+'，revision '+e(compact['search']['revision'])+'；'+str(compact['search']['conversionChecks'])+' 组组件检查，最低余弦相似度 '+f"{compact['search']['minimumCosine']:.6f}"+'。这是与原始浮点模型的数值一致性，不能替代检索质量评价。模拟器另测试猫、狗、汽车的真实图片与中文查询排序、加载/推理内存时间，以及旧索引迁移与重启缓存；小样本不代表整个图库的准确率。</p>'
    body += '<p>首轮验收 build/verification/20261027-113353 发现静音测试仍调用退役 Whisper，缺失模型时触发无 team ID 模拟器的 Background Assets 断言。该轮已中断，不作为完成记录。静音测试已改用现用 SenseVoice，苹果托管查询只允许 SDXL，模拟器禁止调用下载服务，并新增缺失模型的防崩溃回归。</p>'
    if compact.get('package'):
        body += '<p>build 6 IPA 实测 '+byte(compact['package']['ipaBytes'])+'，解压内容 '+byte(compact['package']['payloadBytes'])+'；build 5 IPA 为 '+byte(2205782928)+'。TestFlight 最终裁剪下载流量与手机实际占用未测量。</p>'
background_file=OUT/'background-inference.json'
if background_file.exists():
    background=json.loads(background_file.read_text())
    body += '<h2>后台执行与字幕断点恢复 · build 7</h2><p>iOS 26 使用 BGContinuedProcessingTask，为用户主动开始的字幕、翻译、搜图与轻量贴纸申请持续后台执行，并通过系统任务卡上报阶段与进度。字幕和自动翻译共用一个任务授权；不在后台重新提交前台任务。授权失败或旧系统退回 UIKit 有限后台时间，到期协作取消并保留已完成内容。强退、内存压力和用户取消仍可能终止执行，不能视为无限保活。</p>'
    body += '<p>这些任务整个生命周期使用已验证的 CPU 路径，包含其前台阶段；翻译与搜图不再为这类任务选择 Neural Engine，以免在没有加速器授权时切后台。此策略可能改变实体手机速度，当前没有实机后台速度、时长或授权成功率测量。模拟器不支持真实持续后台调度：状态、过期和迟到回调采用可控调度器测试；另以真实 Core ML 流程验证保存、重启、跳过已识别块与正常运行的结果一致。不能据此声称手机一定获准或后台可运行固定分钟数。</p>'
    body += '<p>字幕每个完整的约 30 秒音频块处理后原子落盘，静音块也记录；断点绑定源文件 SHA-256、语言、原始模型 revision 与解码版本。中断不会覆盖原有完整字幕；所有块完成并提交项目后才清理断点。继续时仍提取音轨，但跳过已保存块的模型推理。翻译逐条保存，图库逐张保存。识别后自动翻译也保留这套恢复能力。</p>'
    body += '<p>轻量贴纸可申请后台继续；进程终止后保存的提示词、模式、步数和种子用于重新生成，不恢复去噪中间状态。大型 SDXL 仍需前台，进入后台时停止并保存生成参数。带字幕视频导出采用软件 Core Image 上下文以避免隐式后台 GPU 调用。精确字幕与通用文字整理模型仍不随包；搜图使用上文的小型语言模型。</p>'
    body += '<p>checkpoint-resume 的计时包含重新提取音轨、该引擎句柄初始化及剩余块的识别，是端到端续算记录；不能当作纯推理或新装 App 冷启动耗时。模拟器回主屏两秒的 UI 用例只证明短暂离开后仍能完成，不证明实体 iOS 持续授权或固定后台时长。</p>'
    if background.get('resumeMeasurement'):
        measured=background['resumeMeasurement']
        body += table(['续算样本','已保存 PCM 帧','复用块数 / 总块数','端到端续算','进程 RSS 起始','进程 RSS 峰值'],[['65 s 合成语音，仅稳定性',measured['savedFrames'],str(measured['resumedChunks'])+' / '+str(measured['totalChunks']),f"{measured['seconds']:.3f} s",byte(measured['residentBaselineBytes']),byte(measured['residentPeakBytes'])]])
        body += '<p>恢复结果与同一音轨完整重跑的原始文字、显示字幕及时间轴比较通过；此处复用一个已完成块，其余块实际推理。真实人声准确率仍使用下方固定中日英样本，不能从合成语音续算推导准确率。</p>'
    if background.get('verification'):
        body += '<p>默认验收记录：<code>'+e(background['verification'])+'</code>；语音真人基准：<code>'+e(background.get('quality','待完成'))+'</code>。实际发布状态见下方苹果交付记录。</p>'
release_file=OUT/'release-status.json'
if release_file.exists():
    release=json.loads(release_file.read_text())
    body += '<h2>TestFlight 交付状态</h2><p>最后核实：'+e(release['checkedAt'])+'。版本 '+e(release['version'])+'（'+e(release['buildNumber'])+'）。</p>'
    body += table(['项目','苹果当前状态','说明'],[[e(item['name']),e(item['state']),e(item['detail'])] for item in release['items']])
    body += '<p>上传、处理通过、提交审核与测试员可安装是不同阶段；本页只记录最后一次实际查询的状态。</p>'
image_research_file=OUT/'image-generation-candidates.json'
if image_research_file.exists():
    research=json.loads(image_research_file.read_text());goal=research['goal']
    body += '<h2>轻量生图选型：约 200 MB / 5 秒目标</h2><p class="note">Pinhole-M 已接入轻量贴纸模式，完整资源随包，保留 SDXL 通用模式。TestFlight 交付以本页苹果实际查询状态为准；尚未通过 iPhone 17 Pro Max 的 5 秒验收。参数量、单个生成网络大小与整套模型资源体积不能混用。</p>'
    body += '<p>目标：'+e(goal['priority'])+'。计时口径：'+e(goal['timing'])+e(goal['coldAndWarm'])+'</p><p>'+e(goal['qualityChoice'])+'</p>'
    body += table(['候选 / 原始来源','用途与分辨率','本项目完整 Core ML 大小','本项目 iPhone 耗时'],[
        ['<a href="'+e(c['source'])+'">'+e(c['name'])+'</a>',e(c['role'])+'<br>'+e(c['resolution']),byte(c['wholeCoreMLBytes']),'未测量' if c['iphoneEndToEndSeconds'] is None else f"{c['iphoneEndToEndSeconds']:.3f} s"] for c in research['candidates']])
    for c in research['candidates']:
        body += '<details><summary>'+e(c['name'])+'：原始数据、步骤和当前状态</summary><p>'+e(c['publishedBenchmark'])+'</p><p>'+e(c['steps'])+'</p><p>'+e(c['localState'])+'</p></details>'
    for backend in ['cpu','mps']:
        source_result=ROOT/'build/image-research'/('pinhole-source-'+backend)/'metrics.json'
        if not source_result.exists(): continue
        result=json.loads(source_result.read_text())
        body += '<h3>Pinhole-M 原始 Python 链路（'+e(backend)+'）</h3><p>'+e(result['environment'])+'，'+str(result['threads'])+' 个 CPU 线程，256×256、'+str(result['steps'])+' 步、CFG '+str(result['cfg'])+'。模型加载 '+f"{result['loadSeconds']:.3f} s"+'；计时前已经对源文件做完整 SHA 校验，OS 文件缓存可能已变暖，不是清空系统缓存的冷启动。以下每次均重新编码提示词、采样、解码并保存 PNG。没有字幕或图片缓存复用，未计 Swift UI 显示，不能换算成手机耗时。</p>'
        body += table(['提示词','种子','实际耗时','首次推理'],[[e(x['prompt']),x['seed'],f"{x['seconds']:.3f} s",'是' if x['firstInference'] else '否'] for x in result['runs']])
    compact_metrics=OUT/'pinhole-coreml-measurements.json'
    if compact_metrics.exists():
        result=json.loads(compact_metrics.read_text())
        body += '<h3>Pinhole-M 转换后的 Core ML 链路</h3><p class="note">'+e(result['environment'])+'。模型资源 '+byte(result['modelBytes'])+'，256×256、20 步、CFG 4；模型与 OS 文件缓存已存在。这不是新装 App 冷加载、不是 iPhone 数据，也没有 Swift UI 的显示计时，不能据此宣称已实现手机 5 秒体验。</p>'
        body += '<p>创建模型及编码空提示词耗时 '+f"{result['load']['seconds']:.3f} s"+'（分词器已预先创建）；首次生成 '+f"{result['runs'][0]['seconds']:.3f} s"+'；后续 10 次平均 '+f"{result['warmMeanSeconds']:.3f} s"+'，P95 '+f"{result['warmP95Seconds']:.3f} s"+'。每次均重新编码提示词、20 步采样、解码并保存 PNG，正式计时不含数值探针。</p>'
        body += table(['序号 / 提示词','实际耗时','RSS 开始','RSS 结束','RSS 峰值','与原始完整链路的像素 PSNR'],[[str(i+1)+' / '+e(x['prompt']),f"{x['seconds']:.3f} s",byte(x['residentBaselineBytes']),byte(x['residentEndBytes']),byte(x['residentPeakBytes']),'—' if 'sourceImagePSNRdB' not in x else f"{x['sourceImagePSNRdB']:.2f} dB"] for i,x in enumerate(result['runs'])])
        body += '<p>三条完整输出的 PSNR 均须达到 30 dB，20 组组件数值检查也必须通过。转换相符不等于模型本身的画质合格；下面保留三条首批样例：狐狸可辨，房屋模糊、火箭变形，属于有明显能力限制的贴纸/图标实验。</p>'
        body += table(['狐狸贴纸','房屋图标','像素火箭'],[['<img width="192" height="192" alt="实际转换模型输出" src="assets/image-research/pinhole-'+str(i)+'.png">' for i in range(3)]])
pinhole_sources=OUT/'pinhole-source-files.json'
if pinhole_sources.exists():
    source_files=json.loads(pinhole_sources.read_text())
    body += '<h3>轻量贴纸：实际原始下载与安装资源</h3><p>转换使用固定 Hugging Face 原始文件。CLIP 原始文件包含未用于 App 的视觉塔，TAESD 原始文件也包含未使用的编码器；App 只包含转换后的 CLIP 文本、Pinhole 生成器和 TAESD 解码器。原始下载总量和随包安装体积不是同一个数值。下表按源文件清单记录大小与 SHA，完整来源和 revision 保存在 JSON 及 conversion.json 中。手机安装后的实际磁盘占用与 TestFlight 设备裁剪流量尚未测量；内置模式不触发模型下载。</p>'
    body += table(['实际原始文件','大小','SHA-256'],[[e(k),byte(v['bytes']),e(v['sha256'])] for k,v in source_files.items()])
native=[m for m in state['metrics'] if m.get('model')=='Pinhole-M FP16']
if native:
    native_run=native[-1]['run'];native=[m for m in native if m['run']==native_run]
    body += '<h3>原生 iOS 模拟器：轻量贴纸验收</h3><p>CPU_ONLY、256×256、20 步、CFG 4。3 组固定原始噪声和参考 PNG 检查 Swift 采样链路；连续 10 次使用 App 的 SplitMix64 + Box–Muller 随机数，检查相同种子确定性、取消与恢复。原生种子不承诺与 Torch 种子相同。中文提示词经内置 SMaLL100 转成英文；此额外耗时计入 App 显示的完成用时。该数值在图片保存完成后记录，未包含 SwiftUI 随后的显示调度。</p>'
    body += table(['阶段','样例','耗时','加载子耗时','推理子耗时','RSS 峰值','与原始图 PSNR'],[[e(m['phase']),e(m.get('detail','')),f"{m['seconds']:.3f} s",'—' if m.get('loadSeconds') is None else f"{m['loadSeconds']:.3f} s",'—' if m.get('inferenceSeconds') is None else f"{m['inferenceSeconds']:.3f} s",byte(m.get('residentPeakBytes')),'—' if 'sourceImagePSNRdB' not in m else f"{m['sourceImagePSNRdB']:.2f} dB"] for m in native])
    body += '<p>加载阶段包含模型句柄、分词器及空提示词，可能有 Core ML 专门化，OS 文件缓存未清空；inferenceSeconds 包含文字编码、采样、解码与 RGB 转换，不包含 PNG 写盘；native-stability 整行耗时还包含 PNG 读回、像素检查与断言；不得直接当作用户等待时间。App 的 elapsed 记录至保存完成。模拟器运行于 Mac，不能视为手机速度或手机内存。首次与后续 9 次分别列出，未使用图片结果缓存。默认验收进程先运行过其他模型，原生表中的 RSS 基线包含此前分配或映射页，不能独立归因于贴纸模型；请结合开始、结束及峰值读取，另保留独立 Mac Core ML 数据。</p>'
candidates=[m for m in state['metrics'] if m.get('phase')=='candidate-inference']
if candidates:
    candidate_run=candidates[-1]['run']
    candidate_metrics=[m for m in state['metrics'] if m['run']==candidate_run and m['model']=='SenseVoiceSmall INT8']
    body += '<h2>SenseVoiceSmall 快速字幕实测</h2><p>SenseVoiceSmall 从固定 Hugging Face 原始 .pt 权重自行转换，239 MB 模型随包加入快速模式；当前版本只保留 SenseVoice 识别；Whisper 已从 App 和主包移除，仅作以下历史与研究对照，已有字幕内容和译文继续保留。前处理为 Kaldi 兼容 16 kHz 单声道 fbank + LFR + CMVN，固定 dither=0；识别网络 INT8 权重、FP32 计算，CPU-only Release 模拟器。候选目前固定 30 秒分段，未启用 VAD 或大模型回退；自动语种由同一次网络计算产生。</p>'
    body += '<p class="note">两者的端到端文本识别耗时均计入音轨提取和解码，但字幕功能尚不等价：Whisper 包含现有逐词对齐，快速模式使用 CTC 时间点、整词/标点分段、阅读时间补偿和去重叠，仍为估计时间轴。速度比不能直接当作完整字幕功能的替换收益。</p>'
    reference_metrics=[m for m in state['metrics'] if m['run']==candidate_run and m['model']=='Whisper Turbo INT8' and m.get('phase') in ['inference','video-inference']]
    research_metrics=[m for m in candidate_metrics if m['phase'] in ['candidate-inference','candidate-video-inference']]
    rows=[]
    for name,metrics,model_id in [('Whisper Turbo INT8',reference_metrics,'openai_whisper-large-v3-turbo-int8'),('SenseVoiceSmall INT8',research_metrics,'sensevoice-small-int8')]:
        assert len(metrics)==12
        duration=sum(m['audioDurationSeconds'] for m in metrics);elapsed=sum(m['seconds'] for m in metrics)
        storage=next(m['assetBytes'] for m in models if m['name']==model_id)
        cer=[]
        for language in ['zh','ja','en']:
            values=[m['characterErrorRate'] for m in metrics if m.get('language')==language]
            cer.append(language+': '+f'{sum(values)/len(values)*100:.2f}%')
        rows.append([e(name),byte(storage),len(metrics),f'{duration:.2f} s',f'{elapsed:.2f} s',f'{elapsed/duration:.3f}','<br>'.join(cer),byte(max(m['residentPeakBytes'] for m in metrics))])
    body += table(['模型','资源大小','输入数','总音频时长','总识别耗时','RTF','真人样本 CER','测试进程 RSS 峰值'],rows)
    ja_rates=[m['characterErrorRate'] for m in research_metrics if m.get('language')=='ja']
    body += '<p>CER 为字符替换、删除、插入数除以参考字符数；本测试忽略标点、空白和大小写，中文先统一为简体。表中每语种是三条样本按句平均，并非总体统计；中文 0% 不代表所有中文视频都无错误。快速模型日文最差单条为 '+f'{max(ja_rates)*100:.2f}%'+'，其中 '+str(sum(r==0 for r in ja_rates))+' 条为 0%。逐条原始文本与显示字幕见下表。</p>'
    word_rows=[]
    for name,metrics in [('Whisper Turbo INT8',reference_metrics),('SenseVoiceSmall INT8',research_metrics)]:
        counts=[]
        for m in metrics:
            if m.get('language')!='en': continue
            tokenize=lambda text: re.findall(r"[a-z0-9]+(?:'[a-z0-9]+)?",text.lower())
            a,b=tokenize(m['reference']),tokenize(m['output'])
            previous=list(range(len(b)+1))
            for i,x in enumerate(a):
                row=[i+1]
                for j,y in enumerate(b): row.append(min(row[j]+1,previous[j+1]+1,previous[j]+(x!=y)))
                previous=row
            counts.append((previous[-1],len(a)))
        word_rows.append([e(name),len(counts),sum(d for d,n in counts),sum(n for d,n in counts),f'{sum(d/n for d,n in counts)/len(counts)*100:.2f}%',f'{sum(d for d,n in counts)/sum(n for d,n in counts)*100:.2f}%'])
    body += '<h3>英文按词错误率 WER</h3><p>由同轮三条英文参考与实际输出重新计算；转小写后以字母数字词切分，保留词内英文撇号，忽略其余标点。按句平均与合并所有词的统计分别列出，不与字符错误率混用。</p>'
    body += table(['模型','英文样本数','词编辑错误数','参考总词数','按句平均 WER','合并 WER'],word_rows)
    reference_time=sum(m['seconds'] for m in reference_metrics)
    candidate_time=sum(m['seconds'] for m in research_metrics)
    body += '<p>同一轮、同一批输入的总耗时比为 '+f'{reference_time/candidate_time:.2f} 倍'+'（Whisper / 候选）。这是单轮模拟器测量，未计模型加载；尚未包含达到现有字幕同步精度所需的额外对齐工作，不能推算实体 iPhone 的加速比例。</p>'
    body += '<p>九条朗读样本中，候选中文 CER 较低，日文和英文仍有地名、术语等错误。三段真实视频均完成，但中文会议的两种模型输出差异明显；没有逐字参考，不给它计算“准确率”，也不把三条中文朗读零错字解释为真实会议零错误。当前使用 SenseVoice 作为唯一字幕识别引擎；Whisper 仅作不随包的研究对照。不能把小样本结果解释为总体准确率。</p>'
    body += table(['加载条件','耗时','footprint 峰值','RSS 峰值'],[[e(m['phase']),f"{m['seconds']:.3f} s",byte(m['peakBytes']),byte(m['residentPeakBytes'])] for m in candidate_metrics if m['phase'].endswith('-load')])
    body += table(['输入','音频时长','总耗时','提取音轨','音频特征','识别网络','文字/近似字幕解码','RTF'],[[e(m['detail']),f"{m['audioDurationSeconds']:.2f} s",f"{m['seconds']:.3f} s",f"{m['extractionSeconds']:.3f} s",f"{m['featureSeconds']:.3f} s",f"{m['recognitionSeconds']:.3f} s",f"{m['decodingSeconds']:.3f} s",f"{m['realTimeFactor']:.3f}"] for m in research_metrics])
    controls=[m for m in candidate_metrics if m['phase']=='candidate-language-control']
    body += '<h3>自动语种与指定语种</h3><p>每种语言取同一条固定真人录音，模型已加载，均重新识别并计入音轨提取。这个对照仅改变该候选的语言提示，不是多模型路由；每种配置单次记录，不能据此宣称稳定提速比例。</p>'
    body += table(['语言','输入','配置','耗时','CER','实际文本'],[[e(m['language']),e(m['detail']),e(m['languageMode']),f"{m['seconds']:.3f} s",f"{m['characterErrorRate']*100:.2f}%",e(m['output'])] for m in controls])
    body += '<details><summary>候选的逐条实际输出</summary>'+table(['输入','参考文本（如有）','模型原始文本','显示字幕'],[[e(m['detail']),e(m.get('reference','真实视频无逐字参考，仅定性检查')),e(m['output']),e(m.get('captionOutput','该历史轮未记录'))] for m in research_metrics])+'</details>'
    candidate_manifest=json.loads((ROOT/'Models/sensevoice-small-int8/conversion.json').read_text())
    agreements=[c['frameArgmaxAgreement'] for c in candidate_manifest['validation'] if c['component']=='Recognizer INT8']
    body += '<p>27 组转换探针均通过：九条固定真人录音分别检查前处理、FP32 识别和 INT8 识别。INT8 探针逐帧 argmax 与原 FP32 模型的一致率最低 '+f'{min(agreements)*100:.2f}%'+'；原生 Swift 的完整前处理和文字解码也须匹配全部九条转换参考文本。数值对齐不等于对所有口音、噪声和字幕时间戳的质量保证。测试记录：<code>'+e(candidate_run)+'</code>。</p>'
    body += '<p>初版全 FP16 转换在两条英文输入上产生非有限 logits 和空输出，已拒绝。原始 FP32 模型九条均为有限值且文字非空；定位到 en_us-1675 的前馈层激活最大 71857.19，超过 FP16 上限 65504，因此最终保留 FP32 激活计算，仅量化存储权重，并增加原生逐帧有限值检查。失败日志保留于 build/quality/benchmark-20261024-120524，原始模型诊断见 build/sensevoice/original-fp32-all-fixtures.json。</p>'
    body += '<p>后续 App 验收曾在 SDXL 的 CPU 编译阶段因磁盘临时空间不足中断（build/verification/20261024-123714），该轮不作为完成记录。清理可重建缓存、校验并共享重复模型文件后，将对照模型及转换环境临时移至内存盘以腾出空间，再运行完整验收；未删除项目媒体或字幕。本页最新语音基准在源文件恢复到正常磁盘路径后运行，没有使用内存盘。最终验收结果见本页末尾。</p>'
    offload_record=ROOT/'build/sensevoice/temporary-ram-offload.json'
    if offload_record.exists() and json.loads(offload_record.read_text()).get('detachedAt'):
        body += '<p>临时移走的文件已逐文件通过 SHA-256 校验并还原至项目原路径，内存盘已卸载；详细记录见 build/sensevoice/temporary-ram-offload.json。</p>'
long_runs=[m for m in state['metrics'] if m.get('phase')=='long-audio-stability']
if long_runs:
    long=long_runs[-1];samples=long.get('chunkResidentBytes',[])
    body += '<h2>快速模式长音轨稳定性</h2><p>输入为 300 秒循环 TTS，只验证连续识别、时间轴边界与内存，不计入真人准确率。所有音轨块均实际执行网络推理，没有复用字幕缓存。</p>'
    body += table(['音频时长','分块数','实际耗时','进程 RSS 峰值','运行记录'],[['300 s',long['chunks'],f"{long['seconds']:.2f} s",byte(long['residentPeakBytes']),e(long['run'])]])
    if len(samples)>=3:
        body += table(['块序号','该块完成时 RSS'],[[i+1,byte(value)] for i,value in enumerate(samples)])
        body += '<p>第 3 块到末块的驻留内存变化为 '+f'{(samples[-1]-samples[2])/1e6:+.2f} MB'+'。此处仍是模拟器测试进程，不能当作 iPhone 占用。</p>'
    if 'extractedAudioSeconds' in long:
        body += '<p>独立提取诊断的 PCM 时长 '+f'{long["extractedAudioSeconds"]:.6f} s'+'。AVAssetReader 各次重采样可能产生细微长度差异，故允许 10–11 块（包括短尾段）；同时要求诊断时长与 300 秒相差不超过 0.1 秒、首尾字幕覆盖及所有字幕不越界且互不重叠。</p>'
if state['runs']:
    smoke_log=ROOT/state['runs'][-1]['path']/'runtime.log'
    smoke_lines=[line.split('FAST_TTS_SMOKE: ',1)[1] for line in smoke_log.read_text(errors='replace').splitlines() if 'FAST_TTS_SMOKE: ' in line] if smoke_log.exists() else []
    if smoke_lines:
        body += '<h3>合成语音冒烟测试的已知错误</h3><p>中文 TTS 的「字幕」被识别为同音的「字母」。该错误没有被修正或隐藏，整个句子的字符错误率必须不超过 10%。此项只验证运行链路，真人准确率仍以固定 FLEURS 样本为准。</p>'
        body += '<pre>'+e('\n'.join(smoke_lines))+'</pre>'
        body += '<p>首轮功能验收 build/verification/20261025-091825 因该关键词的严格匹配及固定 10 块的断言失败，未作为通过记录。下一轮发现独立两次提取的长度存在细微差异，终止后调整短尾段的分块边界检查。随后以整句 CER、实际 PCM 时长及有界分块数重新运行完整验收；未改写模型输出。</p>'
release_scratch=ROOT/'build/release-scratch.json'
if release_scratch.exists() and json.loads(release_scratch.read_text()).get('detachedAt'):
    body += '<p>本次发布前的临时迁移也已校验还原，内存盘已卸载；仅丢弃可重新构建的模拟器 DerivedData。记录见 build/release-scratch.json。最新基准使用恢复后的正常模型及媒体路径。</p>'
performance=[m for m in state['metrics'] if m.get('phase','').startswith('performance-')]
if performance:
    latest_performance_run=performance[-1]['run']
    performance=[m for m in performance if m['run']==latest_performance_run]
    body += '<h2>语音速度专项测量</h2><p>Release 构建，模拟器仅使用 CPU。实时因子 RTF = 实际识别耗时 / 音频时长，低于 1 表示比音频播放更快。包含真实音轨提取、自动语言检测、词级时间戳；不包含已单独测量的 prepare。两轮均重新识别，绕过项目字幕缓存。冷加载前仅删除本测试进程的 Core ML 编译缓存，没有清空系统文件缓存。首次出现字幕的时间从该次识别调用前开始。</p>'
    loads=[m for m in performance if m['phase']!='performance-inference']
    body += table(['加载条件','耗时','footprint 峰值','RSS 峰值','构建'],[[e(m['phase']),f"{m['seconds']:.3f} s",byte(m['peakBytes']),byte(m['residentPeakBytes']),e(m.get('buildConfiguration','未记录'))] for m in loads])
    body += table(['真实视频','第几轮','音频时长','识别耗时','RTF','首条字幕','footprint 峰值','RSS 峰值'],[[e(m['detail']),m['pass'],f"{m['audioDurationSeconds']:.2f} s",f"{m['seconds']:.2f} s",f"{m['realTimeFactor']:.3f}",f"{m['firstCaptionSeconds']:.2f} s",byte(m['peakBytes']),byte(m['residentPeakBytes'])] for m in performance if m['phase']=='performance-inference'])
    comparisons=[m for m in state['metrics'] if m.get('run')==latest_performance_run and m.get('phase') in ['inference','video-inference'] and 'audioDurationSeconds' in m]
    rows=[]
    storage_ids={'Whisper small INT8':'openai_whisper-small','Whisper Turbo FP16':'openai_whisper-large-v3-turbo','Whisper Turbo INT8':'openai_whisper-large-v3-turbo-int8'}
    for name in dict.fromkeys(m['model'] for m in comparisons):
        samples=[m for m in comparisons if m['model']==name]
        seconds=sum(m['seconds'] for m in samples);duration=sum(m['audioDurationSeconds'] for m in samples)
        storage=next(m['assetBytes'] for m in models if m['name']==storage_ids[name])
        error_rates=[]
        for language in ['zh','ja','en']:
            values=[m['characterErrorRate'] for m in samples if m.get('language')==language]
            error_rates.append(language+': '+f'{sum(values)/len(values)*100:.2f}%')
        rows.append([e(name),byte(storage),len(samples),f'{duration:.2f} s',f'{seconds:.2f} s',f'{seconds/duration:.3f}','<br>'.join(error_rates),byte(max(m['residentPeakBytes'] for m in samples))])
    body += '<p>同一批 9 条真人录音和 3 段真实视频的三模型对照（首次推理包含惰性初始化）。CER 仅统计各语言 3 条有逐字参考的真人录音，越低越好：</p>'+table(['模型','模型文件大小','输入数','总音频时长','总识别耗时','总耗时 / 总音频时长','真人录音 CER','进程 RSS 峰值'],rows)
    body += '<p>记录：<code>'+e(latest_performance_run)+'</code>。文件大小不等于运算量；INT8 权重在当前 CPU 后端仍以 FP16 计算，不能因安装体积减半就宣称推理也快一倍。上述数据不能换算成 iPhone 的速度或内存；实体设备使用 CPU + Neural Engine，仍需另测。</p>'
cleanup_file=OUT/'model-cleanup.json'
if cleanup_file.exists():
    cleanup=json.loads(cleanup_file.read_text())
    body += '<h2>本地模型清理</h2><p>清理时间：'+e(cleanup['createdAt'])+'。删除暂缓的 Qwen 权重及其开发缓存、退役的电脑模型服务目录、重复的上传暂存和 INT8 转换别名。转换清单与逐文件校验值保存在 <code>reports/archived-models</code>。该历史阶段曾保留四个模型并把 small 与 Turbo FP16 放入 <code>Models/Benchmarks</code>；这些比较权重后来已清理，清单与质量结果保留在报告中。当前分发清单以上方精简版本为准。</p>'
    body += '<p>各次清理前后磁盘可用空间的实测增量合计 '+byte(cleanup.get('observedFreeBytesIncrease',cleanup['freeBytesAfter']-cleanup['freeBytesBefore']))+'。另移除了已在苹果审核通过、可由保留的源模型重新打包的 SDXL 上传归档；归档 SHA-256 和苹果校验证据仍保留，最终签名 IPA 仍保留。多个目录使用硬链接，不能把目录逻辑体积相加当成释放空间；测量也可能受系统后台写入影响，随后运行测试会再次产生编译缓存。</p>'
dead_cleanup=ROOT/'build/removed-dead-app-payloads.json'
if dead_cleanup.exists():
    removed=json.loads(dead_cleanup.read_text())
    body += '<p>另定位到本 App 在 CoreSimulator containermanagerd 的 Dead 缓存中有 '+str(len(removed['items']))+' 份已卸载安装包。只清理 bundle ID 为 studio.deviceai.iphone 的旧 App payload，保留所有数据容器和项目媒体；该次磁盘可用空间实测增加 '+byte(removed['freeBytesAfter']-removed['freeBytesBefore'])+'。默认验收与语音基准现在会在预检前清理这一类本项目残留。</p>'
body += '<h2>模型来源、体积与安装方式</h2>'
rows=[]
for m in models:
    delivery = '随 IPA 安装；运行时下载 0 MB' if m['bundled'] else ('苹果公网按需下载；未下载额外占用 0 MB → 完成后 '+byte(m['assetBytes']) if m['name']=='sdxl-base' else '仅对照测试 / 暂缓，不随本次包分发')
    if m['archived']: delivery='本地权重已清理，仅保留转换清单；暂缓分发'
    rows.append([e(m['role']), '<a href="https://huggingface.co/'+e(m['source'])+'/tree/'+e(m['revision'])+'">'+e(m['source'])+'</a><br><code>'+e(m['revision'])+'</code>', byte(m['sourceBytes'])+'<br>'+e(m['originalFormat']),byte(m['assetBytes']),e(m['precision'])+'<br>'+e(m['format']),e(delivery)])
body += table(['用途','原始来源 / 固定版本','下载的原始权重','转换后资源','格式','手机获取方式'],rows)
body += '<p>MB 按 1,000,000 字节计算。转换后资源为 conversion.json 中逐文件校验的合计，不含清单本身；IPA/Apple 资源归档压缩体积与安装后体积不同。原始权重下载自 Hugging Face，全部自行转换，App 不连接开发者电脑。普通更新保留项目和已下载资源，完整删除 App 会移除数据。</p>'
ipa_validation=OUT/'package-validation.json'
if not ipa_validation.exists(): ipa_validation=ROOT/'build/testflight/build3-local-validation.json'
if ipa_validation.exists():
    packaged=json.loads(ipa_validation.read_text())
    body += '<p>最近核验的本地 IPA 版本 '+e(packaged['version'])+' ('+e(packaged['build'])+')：IPA 实测 '+byte(packaged['ipaBytes'])+'，解压后安装内容 '+byte(packaged['payloadBytes'])+'。这些数据对应这份归档，当前开发版本资源以模型表为准。TestFlight 的设备裁剪与下载流量由苹果决定。</p>'
pack = ROOT/'build/asset-packs/sdxl-base.aar'
pack_proof=ROOT/'build/asset-packs/sdxl-integrity.json'
pack_bytes=pack.stat().st_size if pack.exists() else (json.loads(pack_proof.read_text())['bytes'] if pack_proof.exists() else None)
if pack_bytes is not None: body += '<p>SDXL 苹果资源上传归档实测：'+byte(pack_bytes)+'；Apple 最终面向设备的下载流量尚未测量。归档清理后仍从上传前的校验记录读取这个数值。</p>'
body += '<h2>加载、推理时间与内存</h2><p>同时记录测试宿主进程的 phys_footprint 与驻留内存 RSS。只看 footprint 会漏掉部分文件映射模型页，因此也列 RSS 峰值；两者均不包含系统其他服务的占用，不等于整台设备消耗。每 50 ms 采样，可能漏过更短的尖峰。加载包含首次 Core ML 专门化。推理使用该行起始内存为基线，不应把多行增量相加。音频推理包含提取音轨；生图首次调用包含逐组件惰性加载。测试间清理模拟器本 App 的编译缓存以控制磁盘占用，所以测试加载多为冷加载，实际重复使用可能更快。</p>'
rows=[]
for m in state['metrics']:
    if 'seconds' not in m: continue
    rows.append([e(m['model']),e(m['phase']),e(m.get('detail','')),f"{m['seconds']:.3f} s",byte(m.get('baselineBytes')),byte(m.get('endBytes')),byte(m.get('peakBytes')),byte(m.get('peakIncreaseBytes')),byte(m.get('residentBaselineBytes')),byte(m.get('residentEndBytes')),byte(m.get('residentPeakBytes')),e(m.get('environment','未标注')),e(m.get('buildConfiguration','历史记录未标注'))])
body += table(['模型','阶段','输入','耗时','footprint 开始','footprint 结束','footprint 峰值','footprint 峰值增量','RSS 开始','RSS 结束','RSS 峰值','环境','构建'],rows) if rows else '<p>验收仍在进行，尚无通过完整验收的性能记录。</p>'
body += '<h2>真人语音与真实视频质量</h2><p>固定 FLEURS 中、日、英各 3 条真人朗读，参考文本来自原始数据。CER 计算字符级编辑距离 / 参考字符数，忽略标点和空格，中文繁简统一；越低越好，插入错误多时可超过 100%。这批小样本不能代表总体准确率。另测带背景音的日文动画、中文会议、英文动画预告片；没有可靠逐字参考的样本只作定性检查。</p>'
quality=[m for m in state['metrics'] if 'characterErrorRate' in m]
groups={}
for m in quality:
    if m['phase'] != 'inference': continue
    key=(m['run'],m['model'],m.get('decodingProfile','legacy'),m['language'])
    groups.setdefault(key,[]).append(m['characterErrorRate'])
if groups:
    body += table(['模型','配置','语言','样本数','平均 CER（逐条等权）','测试记录'],[[e(k[1]),e(k[2]),e(k[3]),len(v),f'{sum(v)/len(v)*100:.2f}%',e(k[0])] for k,v in groups.items()])
body += ('<details><summary>逐条参考文本、实际字幕与控制实验</summary>'+table(['模型','样本','语言','解码配置 / 语言 / 音轨','CER','参考文本','实际字幕'],[[e(m['model']),e(m['detail']),e(m['language']),e(m.get('decodingProfile','legacy'))+' / '+e(m.get('languageMode','auto'))+' / '+e(m.get('audioPreparation','AAC extraction')),f"{m['characterErrorRate']*100:.1f}%",e(m['reference']),e(m['output'])] for m in quality])+'</details>') if quality else '<p>真人模型对照尚未完成，暂不作准确率结论。</p>'
video_results = [m for m in state['metrics'] if m.get('phase')=='video-inference']
if video_results:
    body += '<details><summary>真实视频识别输出（定性检查）</summary>'+table(['模型','视频','配置','实际字幕'],[[e(m['model']),e(m['detail']),e(m.get('decodingProfile','legacy')),e(m['output'])] for m in video_results])+'</details>'
video_sources = ROOT/'build/quality/videos/sources.json'
if video_sources.exists():
    credits=json.loads(video_sources.read_text())
    body += table(['测试视频','来源','许可与署名'],[[e(r['file']),'<a href="'+e(r['source'])+'">原始来源</a>',e(r['license'])+' · '+e(re.sub('<[^>]+>','',r['author']))] for r in credits])
body += '<h2>翻译与缓存边界</h2><p>SMaLL-100 为独立翻译模型，不调用系统翻译或通用大语言模型。采用贪心解码和按 token 长度拆分；小模型可能漏译、误译。原始模型会把「字幕 / subtitles」译成「标题」，App 使用有限术语表纠正，并在转换清单保留原始输出；这不是模型本身准确率的改善。识别结果、每条完成的译文、显示模式保存在本机。重复打开或导入相同文件复用 SHA-256 对应项目；编辑原文后仅该条译文失效；取消翻译保留已完成条目。</p>'
translation_manifest=json.loads((ROOT/'Models/small100/conversion.json').read_text())
body += table(['输入','目标','原始模型输出','术语修正后的输出'],[[e(r['text']),e(r['target']),e(r['rawTranslation']),e(r['translation'])] for r in translation_manifest['validation']])
if translation_manifest.get('numericalValidation'):
    checks=translation_manifest['numericalValidation']
    body += '<p>翻译编译产物的 12 组组件探针均通过：最低 PSNR '+f"{min(c['psnrVsFP32'] for c in checks):.2f}"+' dB，最低余弦相似度 '+f"{min(c['cosine'] for c in checks):.6f}"+'。这是转换数值对齐检查，不能代替语义翻译评估。</p>'
body += '<h2>本轮问题与修正</h2><ul><li>历史 Whisper small 在真人样本中有同音错字、术语错误和无关语言内容，早期曾改用 826 MB Turbo INT8。当前已按要求移除精确字幕，只分发 239 MB SenseVoice；小模型局限和同批基准见上文。量化体积缩小不代表运行内存按同样比例缩小。</li><li>补齐原模型 generation_config.json 的非语音符号抑制设置；保留旧解码配置作为对照。指定语言、原始 PCM 与 AAC 的控制结果逐条列在上方。</li><li>系统异步导出在启动和处理中取消均曾卡住。音轨改为有界 16 kHz 单声道浮点 PCM 流式读取，保留时间空隙，每块检查取消；输出放在本任务独立临时目录。视频导出使用回调 API，并串行启动和取消，确保只结束一次，实际轮询原生 progress。回归交替取消 12 次音轨任务与 4 次视频导出，并检查原生任务停止及临时文件清理。最终是否通过以验收记录为准。</li><li>静态检查修复异常时间戳转 Int 越界的风险，加入 NaN、无穷大、超大正负值及损坏字幕回归。</li><li>首次长音轨测试发现合成样本只有 295.88 秒；改为先解码 PCM 再循环，确保测试输入确实为 300 秒。该问题属于样本构造，音轨提取保持原文件时长。</li></ul>'
body += '<h2>默认验收与稳定性</h2><pre>bash scripts/verify_ios.sh\nbash scripts/benchmark_speech.sh</pre><p>第一条检查字幕解析与坏时间戳、播放器导入/导出、三语言运行、翻译分词、译文持久化、取消恢复、连续启动任务、非法文件、反复切换页面。SDXL 默认只跑 1 步验证兼容性，不能据此判断成图质量。第二条对照真人样本与候选语音模型。任何必选测试失败或跳过都不能作为完成标记。</p>'
body += '<p>进度与准确率分开：音轨提取按已写入的 16 kHz 音频帧数计算；识别按已完成字幕所覆盖的音频时间计算，解码结束前最多显示 99%；翻译按已保存的有效译文条数计算，缓存条目计入完成量。模型加载显示不确定进度。界面百分比不是识别置信度，质量只通过有参考文本的 CER 对照评估。当前精简基准固定对比 SenseVoice 与退役 Whisper INT8，二者均须完成同一批 9 条真人样本和 3 段视频。SenseVoice 每语言按句平均 CER ≤10%、单条 ≤25%，原始识别与显示字幕均须非空；另须完成六组语种控制与冷/热加载。旧三模型基准门槛只属于历史结果，不要求重新下载已退役权重。</p>'
for run in state['runs']:
    body += '<p>通过的验收：<code>'+e(run['path'])+'</code></p>'
    body += table(['套件','通过','失败','跳过'],[[e(k),v.get('passedTests',0),v.get('failedTests',0),v.get('skippedTests',0)] for k,v in run['summaries'].items()])
if state.get('finalQualityRun'):
    q=state['finalQualityRun'];s=q['summary']
    body += '<p>最终真人样本对照及控制实验：<code>'+e(q['path'])+'</code></p>'
    body += table(['通过','失败','跳过'],[[s['passedTests'],s['failedTests'],s['skippedTests']]])
body += '<h2>资料</h2><ul>'+''.join('<li><a href="'+url+'">'+title+'</a></li>' for title,url in [('FLEURS 原始真人语音 / CC BY 4.0','https://huggingface.co/datasets/google/fleurs'),('SMaLL-100 原始模型 / MIT','https://huggingface.co/alirezamsh/small100'),('Whisper Turbo 原始模型','https://huggingface.co/openai/whisper-large-v3-turbo'),('Apple 托管资源包','https://developer.apple.com/documentation/backgroundassets/creating-managed-asset-packs')])+'</ul>'
css='body{font:16px/1.65 system-ui,-apple-system,sans-serif;color:#192e38;max-width:1480px;margin:auto;padding:40px 24px;background:#f7faf9}h1{font-size:36px}h2{margin-top:42px}table{border-collapse:collapse;background:white;width:100%;font-size:14px}th,td{padding:12px;text-align:left;border-bottom:1px solid #dde6e3;vertical-align:top}th{background:#e9f1ee;white-space:nowrap}.scroll{overflow-x:auto}code{font-size:12px;overflow-wrap:anywhere}.note{background:#e7f1ed;padding:18px;border-left:4px solid #307362}.meta{color:#61716c}a{color:#24634f}pre{padding:18px;background:#e9f1ee}'
(OUT/'deviceai-model-report.html').write_text('<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>随身 AI 模型与测试报告</title><style>'+css+'</style><body>'+body+'</body></html>')
print(OUT/'deviceai-model-report.html')
