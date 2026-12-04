"""Validate the signed archive and record its model and source checksums."""
import argparse
import hashlib
import json
import plistlib
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--archive', type=Path, required=True)
parser.add_argument('--build', required=True)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
app = args.archive / 'Products/Applications/DeviceAI.app'
info = plistlib.loads((app / 'Info.plist').read_bytes())
assert info['CFBundleVersion'] == args.build
assert info['CFBundleShortVersionString'] == '0.1.0'
assert info['CFBundleIdentifier'] == 'studio.deviceai.iphone'
extension = plistlib.loads((app / 'Extensions/AssetDownloader.appex/Info.plist').read_bytes())
assert extension['CFBundleVersion'] == args.build
assert extension['CFBundleIdentifier'] == 'studio.deviceai.iphone.models'
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
expected = {'sensevoice-small-int8', 'chinese-clip-b16-int8', 'small100', 'pinhole-m-fp16'}
if int(args.build) >= 8: expected.add('kokoro-82m-zh')
if int(args.build) >= 9:
    expected.add('qwen25-photo-query-int4')
    assert info.get('NSPhotoLibraryUsageDescription')
assert {p.name for p in (app / 'Models').iterdir() if p.is_dir()} == expected
models = {}
for name in sorted(expected):
    folder = app / 'Models' / name
    manifest = json.loads((folder / 'conversion.json').read_text())
    assert manifest == json.loads((ROOT / 'Models' / name / 'conversion.json').read_text())
    for relative, asset in manifest['files'].items():
        file = folder / relative
        assert not Path(relative).is_absolute() and '..' not in Path(relative).parts
        assert not file.is_symlink()
        assert file.stat().st_size == asset['bytes'], str(file)
        assert hashlib.file_digest(file.open('rb'), 'sha256').hexdigest() == asset['sha256'], str(file)
    models[name] = sum(a['bytes'] for a in manifest['files'].values())
assert (app / 'Pinhole-OpenRAIL.txt').is_file()
sources = {}
for base in ['Sources/Core', 'Sources/iOS', 'Sources/AssetDownloader', 'Resources', 'Config', 'Vendor/DeviceAIPhonemizers']:
    for file in (ROOT / base).rglob('*'):
        if file.is_file() and '.build' not in file.parts:
            sources[str(file.relative_to(ROOT))] = hashlib.file_digest(file.open('rb'), 'sha256').hexdigest()
sources['project.yml'] = hashlib.sha256((ROOT / 'project.yml').read_bytes()).hexdigest()
size = sum(p.stat().st_size for p in app.rglob('*') if p.is_file())
assert size < 4_000_000_000
record = dict(version=info['CFBundleShortVersionString'], build=info['CFBundleVersion'],
              models=models, appBytes=size, sourceSHA256=sources)
if int(args.build) >= 8:
    resources = {}
    for file in (ROOT / 'Vendor/DeviceAIPhonemizers/Sources/DeviceAIPhonemizers/Resources').glob('*.json'):
        packaged = [p for p in app.rglob(file.name) if 'DeviceAIPhonemizers_DeviceAIPhonemizers.bundle' in p.parts]
        assert packaged, f'Missing offline phonemizer: {file.name}'
        for p in packaged:
            digest = hashlib.sha256(file.read_bytes()).hexdigest()
            assert hashlib.sha256(p.read_bytes()).hexdigest() == digest
            resources[str(p.relative_to(app))] = dict(bytes=file.stat().st_size, sha256=digest)
    record['phonemizerResources'] = resources
if int(args.build) >= 9:
    places = (app / 'PhotoPlaces.tsv').read_bytes()
    provenance = json.loads((ROOT / 'Models/photo-places-source.json').read_text())
    assert hashlib.sha256(places).hexdigest() == provenance['catalogSHA256']
    record['photoPlacesResource'] = dict(bytes=len(places), sha256=provenance['catalogSHA256'])
if int(args.build) >= 7:
    assert 'processing' in info.get('UIBackgroundModes', []), 'Background processing mode missing from archive'
    assert 'studio.deviceai.iphone.inference.*' in info.get('BGTaskSchedulerPermittedIdentifiers', []), 'Task identifier missing'
    record['backgroundProcessing'] = True
args.output.write_text(json.dumps(record, ensure_ascii=False, indent=2) + '\n')
print(json.dumps({k: v for k, v in record.items() if k != 'sourceSHA256'}, indent=2))
