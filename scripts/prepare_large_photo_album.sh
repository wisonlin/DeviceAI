#!/bin/bash
# Seed synthetic PhotoKit metadata once per dedicated QA simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="$1"
FIXTURES="build/fixtures/photo-album-large"
MARKER="$FIXTURES/installed-$SIMULATOR_ID-v1"
if [ ! -f "$MARKER" ]; then
    xcrun swift scripts/prepare_photo_album_fixtures.swift --large
    xcrun simctl addmedia "$SIMULATOR_ID" "$FIXTURES"/*.jpg
    touch "$MARKER"
fi
