#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="${DEVICEAI_SIMULATOR_ID:-$(python3 scripts/find_qa_simulator.py)}"
RUN_DIR="build/quality/benchmark-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR"
python3 scripts/clean_simulator_payloads.py --simulator "$SIMULATOR_ID" > "$RUN_DIR/simulator-cleanup.json"
python3 -c 'import shutil; assert shutil.disk_usage(".").free >= 10*1024**3, "Speech benchmark requires 10 GiB free for Core ML caches"'
.venv-convert/bin/python scripts/prepare_quality_fixtures.py > "$RUN_DIR/fixtures.log" 2>&1
.venv-convert/bin/python scripts/prepare_video_fixtures.py > "$RUN_DIR/videos.log" 2>&1
export TEST_RUNNER_DEVICEAI_QUALITY_FIXTURES="$PWD/build/quality/fleurs"
export TEST_RUNNER_DEVICEAI_CLEAR_TEST_MODEL_CACHE=1
# Current shipping engine plus the retained INT8 Whisper research baseline.
# Retired FP16/small comparison models are not required for this release profile.
export TEST_RUNNER_DEVICEAI_RETIRED_WHISPER_ROOT="$PWD/Models/openai_whisper-large-v3-turbo-int8"
python3 - "$RUN_DIR" <<'PYPROFILE'
import json,sys,hashlib
from pathlib import Path
root=Path.cwd()
assert (root/'Models/openai_whisper-large-v3-turbo-int8/conversion.json').is_file(), "Retired reference must be available for the pinned comparison"
assert (root/'Models/sensevoice-small-int8/conversion.json').is_file(), "Shipping speech model is required"
reference=root/'Models/openai_whisper-large-v3-turbo-int8'
manifest=json.loads((reference/'conversion.json').read_text())
assert manifest['originalRepository']=='openai/whisper-large-v3-turbo' and manifest['originalRevision']=='41f01f3fe87f28c78e2fbf8b568835947dd65ed9'
for relative,asset in manifest['files'].items():
 file=reference/relative
 assert not Path(relative).is_absolute() and '..' not in Path(relative).parts
 assert file.stat().st_size==asset['bytes'] and hashlib.file_digest(file.open('rb'),'sha256').hexdigest()==asset['sha256'],relative
Path(sys.argv[1],'benchmark-profile.json').write_text(json.dumps(dict(profile='compact-shipping',shipping='SenseVoiceSmall INT8',reference='Whisper Turbo INT8',referenceBundled=False))+'\n')
PYPROFILE
CANDIDATE_TESTS=()
if [[ -f Models/sensevoice-small-int8/conversion.json ]]; then
  python3 - <<'PY' > "$RUN_DIR/candidate-integrity.log"
import json,hashlib
from pathlib import Path
root=Path('Models/sensevoice-small-int8');m=json.loads((root/'conversion.json').read_text())
assert m['originalRevision']=='3847d57b6bdf2dd8875cb1508d2af43d80a16bf7' and m['convertedLocally']
assert len(m['validation'])==27 and all(c['passed'] for c in m['validation'])
assert 'FP32 recognition' in m['precision'], 'Numerically unsafe FP16 candidate rejected'
for rel,v in m['files'].items():
 p=root/rel;assert p.is_file() and p.stat().st_size==v['bytes']
 assert hashlib.file_digest(p.open('rb'),'sha256').hexdigest()==v['sha256'],rel
print('Pinned SenseVoice candidate: all files and conversion probes verified')
PY
  export TEST_RUNNER_DEVICEAI_SENSEVOICE_MODEL_ROOT="$PWD/Models/sensevoice-small-int8"
  CANDIDATE_TESTS=(-only-testing:DeviceAIPhoneTests/SenseVoiceCandidateTests)
fi
xcodegen generate > "$RUN_DIR/project.log"
xcrun simctl bootstatus "$SIMULATOR_ID" -b > "$RUN_DIR/simulator.log"
xcodebuild -project DeviceAI.xcodeproj -scheme DeviceAISpeechTests -configuration Release \
 -destination "platform=iOS Simulator,id=$SIMULATOR_ID" -derivedDataPath build/iOS \
 -clonedSourcePackagesDirPath build/DerivedData/SourcePackages -disableAutomaticPackageResolution \
 -skipPackageUpdates -parallel-testing-enabled NO -test-timeouts-enabled YES \
 -default-test-execution-time-allowance 900 -maximum-test-execution-time-allowance 900 \
 CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
 -only-testing:DeviceAIPhoneTests/CompactSpeechQualityTests "${CANDIDATE_TESTS[@]}" -resultBundlePath "$RUN_DIR/quality.xcresult" test > "$RUN_DIR/quality.log" 2>&1
xcrun xcresulttool get test-results summary --path "$RUN_DIR/quality.xcresult" --format json > "$RUN_DIR/summary.json"
python3 scripts/model_report.py --quality-log "$RUN_DIR/quality.log"
printf '%s\n' "$RUN_DIR" > build/quality/latest-passed.txt
printf 'PASS: %s\n' "$RUN_DIR"
