#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 scripts/bundle_speech_model.py
xcodegen generate
xcodebuild -project DeviceAI.xcodeproj -scheme DeviceAI -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/iPhone \
  -clonedSourcePackagesDirPath build/DerivedData/SourcePackages \
  -disableAutomaticPackageResolution -skipPackageUpdates -allowProvisioningUpdates \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build > build/build-device.log 2>&1
codesign --verify --deep --strict build/iPhone/Build/Products/Release-iphoneos/DeviceAI.app
deviceai_package="$(mktemp -d "$PWD/build/PhonePackage.XXXXXX")"
trap 'rm -rf "$deviceai_package"' EXIT
mkdir -p "$deviceai_package/Payload"
ditto build/iPhone/Build/Products/Release-iphoneos/DeviceAI.app "$deviceai_package/Payload/DeviceAI.app"
deviceai_archive="$deviceai_package/DeviceAI-iPhone.ipa"
(cd "$deviceai_package" && /usr/bin/zip -qry "$deviceai_archive" Payload)
mv "$deviceai_archive" build/DeviceAI-iPhone.ipa
printf '%s\n' "$PWD/build/DeviceAI-iPhone.ipa"
