#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/fixtures
# Deterministic synthetic regression media, kept separate from human quality clips.
ffmpeg -hide_banner -loglevel error -y -i Tests/Fixtures/Speech/ja.m4a -c:a pcm_s16le build/fixtures/ja-loop-source.wav
ffmpeg -hide_banner -loglevel error -y -stream_loop -1 -i build/fixtures/ja-loop-source.wav -t 300 -c:a pcm_s16le build/fixtures/long-5min.wav
ffmpeg -hide_banner -loglevel error -y -f lavfi -i color=c=black:s=160x90:r=10 -t 2 -c:v libx264 -pix_fmt yuv420p -an build/fixtures/no-audio.mp4
ffmpeg -hide_banner -loglevel error -y -f lavfi -i anullsrc=r=16000:cl=mono -t 8 -c:a pcm_s16le build/fixtures/silence.wav
python3 -c 'from pathlib import Path; root=Path("build/fixtures"); assert all((root/n).is_file() for n in ["cats.png","dog.png","car.jpg"]), "Restore the three photo-search fixtures before running verification"'
