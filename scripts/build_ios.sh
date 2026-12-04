#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/bundle_speech_model.py
xcodegen generate
xcodebuild -project DeviceAI.xcodeproj -scheme DeviceAI -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/iOS \
  -clonedSourcePackagesDirPath build/DerivedData/SourcePackages \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build > build/build-ios.log 2>&1
printf '%s\n' "$PWD/build/iOS/Build/Products/Debug-iphonesimulator/DeviceAI.app"
