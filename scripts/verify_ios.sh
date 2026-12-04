#!/bin/bash
# Default simulator acceptance. Nonzero exit means the work is not accepted.
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="${DEVICEAI_SIMULATOR_ID:-$(python3 scripts/find_qa_simulator.py)}"
RUN_DIR="build/verification/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR"
python3 scripts/clean_simulator_payloads.py --simulator "$SIMULATOR_ID" > "$RUN_DIR/simulator-cleanup.json"
python3 -c 'import shutil; free=shutil.disk_usage(".").free; assert free >= 10*1024**3, "Simulator verification requires 10 GiB free for Core ML compilation caches"'
python3 scripts/bundle_speech_model.py > "$RUN_DIR/models.log"
python3 scripts/prepare_runtime_models.py > "$RUN_DIR/runtime-models.json"
bash scripts/prepare_test_fixtures.sh > "$RUN_DIR/fixtures.log" 2>&1
xcodegen generate > "$RUN_DIR/project.log"
xcrun simctl bootstatus "$SIMULATOR_ID" -b > "$RUN_DIR/simulator.log"
export TEST_RUNNER_DEVICEAI_MODEL_ROOT="${DEVICEAI_MODEL_ROOT:-$PWD/build/RuntimeModels}"
export TEST_RUNNER_DEVICEAI_FIXTURES_ROOT="$PWD/build/fixtures"
export TEST_RUNNER_DEVICEAI_IMAGE_TEST_STEPS=1
export TEST_RUNNER_DEVICEAI_CLEAR_TEST_MODEL_CACHE=1
COMMON=(-project DeviceAI.xcodeproj -configuration Debug -destination "platform=iOS Simulator,id=$SIMULATOR_ID" -derivedDataPath build/iOS -clonedSourcePackagesDirPath build/DerivedData/SourcePackages -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 600 -maximum-test-execution-time-allowance 600 CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
xcodebuild "${COMMON[@]}" -scheme DeviceAISpeechTests -resultBundlePath "$RUN_DIR/runtime.xcresult" \
  -skip-testing:DeviceAIPhoneTests/PhoneIntegrationTests/testQwenShortAnswerInIOSRuntime \
  -skip-testing:DeviceAIPhoneTests/PhoneIntegrationTests/testQwenExtractsConcreteTasksInIOSRuntime \
  -skip-testing:DeviceAIPhoneTests/SpeechQualityTests \
  -skip-testing:DeviceAIPhoneTests/CompactSpeechQualityTests \
  -skip-testing:DeviceAIPhoneTests/SenseVoiceCandidateTests test > "$RUN_DIR/runtime.log" 2>&1
# The simulator can reuse an older UI runner's discovered methods after an update.
# Remove only the test harness; preserve the app, projects and media containers.
if xcrun simctl get_app_container "$SIMULATOR_ID" studio.deviceai.DeviceAIUITests.xctrunner app >/dev/null 2>&1; then
  xcrun simctl uninstall "$SIMULATOR_ID" studio.deviceai.DeviceAIUITests.xctrunner
fi
# Add the four synthetic PhotoKit fixtures once per QA simulator. The UI test
# exercises the system authorization dialog and searches these dated GPS photos.
ALBUM_FIXTURES="build/fixtures/photo-album"
if [ ! -f "$ALBUM_FIXTURES/installed-$SIMULATOR_ID-v1" ]; then
  xcrun swift scripts/prepare_photo_album_fixtures.swift
  xcrun simctl addmedia "$SIMULATOR_ID" "$ALBUM_FIXTURES"/*.jpg
  touch "$ALBUM_FIXTURES/installed-$SIMULATOR_ID-v1"
fi
# The UI suite also includes the large album search/cancellation regression.
bash scripts/prepare_large_photo_album.sh "$SIMULATOR_ID"
# The lifecycle suite first verifies a fresh grant, then relaunches with
# established permission and checks that indexing keeps running across tabs.
xcrun simctl privacy "$SIMULATOR_ID" reset photos studio.deviceai.iphone
xcodebuild "${COMMON[@]}" -scheme DeviceAI -resultBundlePath "$RUN_DIR/ui.xcresult" \
  -only-testing:DeviceAIUITests test > "$RUN_DIR/ui.log" 2>&1
for SUITE in runtime ui; do
  xcrun xcresulttool get test-results summary --path "$RUN_DIR/$SUITE.xcresult" --format json > "$RUN_DIR/$SUITE-summary.json"
done
python3 - "$RUN_DIR" <<'PY'
import json, sys
from pathlib import Path
run = Path(sys.argv[1])
runtime = json.loads((run / 'runtime-summary.json').read_text())
assert runtime['passedTests'] >= 56, 'All runtime checks, including native TTS and local photo search, must execute'
runtime_log = (run / 'runtime.log').read_text()
assert "testBackgroundExpirationPersistsRealSpeechAndRestartResumesWithoutReplacingOldCaptionsEarly]' passed" in runtime_log
assert "testAutomaticTranslationUsesTheSameContinuedSession]' passed" in runtime_log
assert "testBundledSpeechAudioIntelligibilityAndMeasuredRuntime]' passed" in runtime_log
assert "testSavedAudioCacheSurvivesNewEngineAndCancellationDoesNotCommitPartialWav]' passed" in runtime_log
assert "testBundledSmallLanguageModelProducesUsableSearchPlans]' passed" in runtime_log
assert "testImportedPhotosAreFilteredBeforeRealCLIPRankingAndIndexIsReused]' passed" in runtime_log
assert "testFastPathExtractsExplicitCluesWithoutSendingPureVisualTermsToQwen]' passed" in runtime_log
assert "testAlbumCacheKeepsExistingVectorsAndRejectsEditedAsset]' passed" in runtime_log
summary = json.loads((run / 'ui-summary.json').read_text())
assert summary['passedTests'] >= 9, 'All required UI scenarios must execute'
log = (run / 'ui.log').read_text()
assert "testBundledStickerGenerationAndHistoryAfterRelaunch]' passed" in log, "Bundled sticker UI scenario did not pass"
assert "testStickerProcessingSurvivesAShortTripToTheHomeScreen]' passed" in log, "Background/foreground UI scenario did not pass"
assert "testTextToSpeechPlaybackAndPersistedHistory]' passed" in log, "Native TTS playback and history UI scenario did not pass"
assert "testPhotoQueryShowsEditableDatePlaceAndVisualFilters]' passed" in log, "Photo query filters were not verified"
assert "testLargeAlbumReturnsBeforeIndexCompletesAndAcceptsAnotherQuery]' passed" in log, "Large album search was not verified"
assert "testAlbumIndexesOnLaunchKeepsRunningAcrossTabsAndResumesAfterCancellation]' passed" in log, "Album startup and continuation were not verified"
assert "testAFirstLaunchDoesNotAskForPhotoPermissionUntilRequested]' passed" in log, "Launch without album authorization was not verified"
PY
python3 scripts/model_report.py --run "$RUN_DIR"
printf '%s\n' "$RUN_DIR" > build/verification/latest-passed.txt
printf 'PASS: %s\n' "$RUN_DIR"
