#!/bin/bash
# Real PhotoKit assets on the DeviceAI QA simulator; do not use a physical device.
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="${DEVICEAI_SIMULATOR_ID:-$(python3 scripts/find_qa_simulator.py)}"
RUN_DIR="build/photo-search-speed/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR"
python3 -c 'import shutil; assert shutil.disk_usage(".").free >= 10*1024**3'
python3 scripts/bundle_speech_model.py > "$RUN_DIR/models.log"
xcodegen generate > "$RUN_DIR/project.log"
xcrun simctl bootstatus "$SIMULATOR_ID" -b > "$RUN_DIR/simulator.log"
bash scripts/prepare_large_photo_album.sh "$SIMULATOR_ID"
COMMON=(-project DeviceAI.xcodeproj -configuration Debug -destination "platform=iOS Simulator,id=$SIMULATOR_ID"
  -derivedDataPath build/iOS -clonedSourcePackagesDirPath build/DerivedData/SourcePackages
  -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
xcodebuild "${COMMON[@]}" -scheme DeviceAIPhotoSpeed -resultBundlePath "$RUN_DIR/speed.xcresult" test > "$RUN_DIR/speed.log" 2>&1
xcrun xcresulttool get test-results summary --path "$RUN_DIR/speed.xcresult" --format json > "$RUN_DIR/summary.json"
python3 - "$RUN_DIR" <<'PY'
import json, sys
from pathlib import Path
run = Path(sys.argv[1])
summary = json.loads((run / 'summary.json').read_text())
assert summary['passedTests'] == 1 and summary['failedTests'] == summary['skippedTests'] == 0
log = (run / 'speed.log').read_text()
assert 'DEVICEAI_PHOTO_SPEED:' in log
assert "testLargeAlbumReturnsBeforeIndexCompletesAndAcceptsAnotherQuery]' passed" in log
PY
printf '%s\n' "$RUN_DIR" > build/photo-search-speed/latest-passed.txt
printf 'PASS: %s\n' "$RUN_DIR"
