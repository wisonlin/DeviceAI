"""Bundle our verified small multilingual speech model without a network source."""
from pathlib import Path
import hashlib
import json
import os
import errno
import shutil

root = Path(__file__).resolve().parents[1]
names = ["sensevoice-small-int8", "chinese-clip-b16-int8", "small100", "pinhole-m-fp16", "kokoro-82m-zh", "qwen25-photo-query-int4"]
places = json.loads((root / "Models/photo-places-source.json").read_text())
assert hashlib.sha256((root / "Resources/PhotoPlaces.tsv").read_bytes()).hexdigest() == places["catalogSHA256"]
for name in names:
    source = root / "Models" / name
    destination = root / "build/BundledModels/Models" / name
    manifest_file = source / "conversion.json"
    if not manifest_file.is_file():
        raise SystemExit(f"内置模型缺失：{name}。请先运行对应转换脚本并完成校验。")
    manifest = json.loads(manifest_file.read_text())
    assert manifest["convertedLocally"]
    if name == "sensevoice-small-int8":
        assert manifest["originalRepository"] == "FunAudioLLM/SenseVoiceSmall"
        assert manifest["originalRevision"] == "3847d57b6bdf2dd8875cb1508d2af43d80a16bf7"
        assert 'FP32 recognition' in manifest['precision']
        assert len(manifest['validation']) == 27 and all(c['passed'] for c in manifest['validation'])
    elif name == "chinese-clip-b16-int8":
        assert manifest["originalRepository"] == "OFA-Sys/chinese-clip-vit-base-patch16"
        assert manifest["originalRevision"] == "36e679e65c2a2fead755ae21162091293ad37834"
        assert manifest["embeddingDimension"] == 512
        assert len(manifest["validation"]) == 12
        assert all(c.get("cosine",c.get("imageCosine",0)) >= .995 for c in manifest["validation"])
        assert sum(a["bytes"] for a in manifest["files"].values()) < 300_000_000
        assert hashlib.sha256((root / "scripts/convert_chinese_clip_base.py").read_bytes()).hexdigest() == manifest["conversionScriptSHA256"]
    elif name == "pinhole-m-fp16":
        assert manifest["originalRepository"] == "nuhmanpk/pinhole-m"
        assert manifest["originalRevision"] == "b7a6e42ec47f92019079562850339aeac7407ac8"
        assert not manifest["benchmarkOnly"]
        assert len(manifest["validation"]) == 20 and all(c["passed"] for c in manifest["validation"])
        assert hashlib.sha256((root / "scripts/convert_pinhole.py").read_bytes()).hexdigest() == manifest["conversionScriptSHA256"]
    elif name == "kokoro-82m-zh":
        assert manifest["originalRepository"] == "hexgrad/Kokoro-82M-v1.1-zh"
        assert manifest["originalRevision"] == "01e7505bd6a7a2ac4975463114c3a7650a9f7218"
        assert len(manifest["validation"]) >= 16 and all(c["passed"] for c in manifest["validation"])
        assert sum(a["bytes"] for a in manifest["files"].values()) < 250_000_000
        assert hashlib.sha256((root / "scripts/convert_kokoro.py").read_bytes()).hexdigest() == manifest["conversionScriptSHA256"]
        dictionary = root / "Vendor/DeviceAIPhonemizers/Sources/DeviceAIPhonemizers/Resources/pinyin.json"
        assert hashlib.sha256(dictionary.read_bytes()).hexdigest() == manifest["dictionary"]["sha256"]
        for filename, checksum in manifest['exporterSHA256'].items():
            assert hashlib.sha256((root / 'Vendor/KokoroExport' / filename).read_bytes()).hexdigest() == checksum
    elif name == "qwen25-photo-query-int4":
        assert manifest["originalRepository"] == "Qwen/Qwen2.5-0.5B-Instruct"
        assert manifest["originalRevision"] == "7ae557604adf67be50417f59c2c2f167def9a775"
        assert manifest["cacheShape"] == [48, 2, 512, 64]
        assert len(manifest["validation"]) >= 8 and all(check["passed"] for check in manifest["validation"])
        assert sum(a["bytes"] for a in manifest["files"].values()) < 300_000_000
        assert hashlib.sha256((root / "scripts/convert_photo_query.py").read_bytes()).hexdigest() == manifest["conversionScriptSHA256"]
        assert hashlib.sha256((root / "Resources/PhotoQueryPrompt.txt").read_bytes()).hexdigest() == manifest["files"]["prompt.txt"]["sha256"]
    else:
        assert manifest["originalRepository"] == "alirezamsh/small100"
        assert manifest["originalRevision"] == "8ab680e26a596d2e3d2d2d17ae0f68df1037328c"
        assert manifest["validation"] and manifest["sharedVocabulary"]
        assert len(manifest["numericalValidation"]) == 12
        assert all(check["passed"] and check["psnrVsFP32"] >= 25 and check["cosine"] >= 0.99 for check in manifest["numericalValidation"])
    for relative, asset in manifest["files"].items():
        path = Path(relative)
        if path.is_absolute() or ".." in path.parts:
            raise RuntimeError("Unsafe model path")
        original = source / path
        if original.stat().st_size != asset["bytes"]:
            raise RuntimeError(f"Incomplete bundled model: {relative}")
        checksum = hashlib.sha256()
        with original.open("rb") as handle:
            for chunk in iter(lambda: handle.read(8 * 1024 * 1024), b""):
                checksum.update(chunk)
        if checksum.hexdigest() != asset["sha256"]:
            raise RuntimeError(f"Bundled model checksum failed: {relative}")
        target = destination / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists() and not os.path.samefile(original, target):
            target.unlink()
        if not target.exists():
            try:
                os.link(original, target)
            except OSError as error:
                if error.errno != errno.EXDEV: raise
                shutil.copy2(original, target)
    destination.mkdir(parents=True, exist_ok=True)
    staged_manifest = destination / "conversion.json"
    manifest_bytes = manifest_file.read_bytes()
    if not staged_manifest.exists() or staged_manifest.read_bytes() != manifest_bytes:
        staged_manifest.write_bytes(manifest_bytes)
    print(f"Verified and bundled {name}: {sum(a['bytes'] for a in manifest['files'].values()):,} bytes")

# This directory is generated staging, never the source model or user data.
import shutil
for staged in (root / "build/BundledModels/Models").iterdir():
    if staged.is_dir() and staged.name not in names:
        shutil.rmtree(staged)
