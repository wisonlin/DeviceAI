"""Verify an exported IPA against its archive and completed acceptance runs."""
import argparse
import hashlib
import json
import plistlib
import stat
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--ipa', type=Path, required=True)
parser.add_argument('--archive-validation', type=Path, required=True)
args = parser.parse_args()
archive = json.loads(args.archive_validation.read_text())
for relative, checksum in archive['sourceSHA256'].items():
    assert hashlib.sha256((ROOT / relative).read_bytes()).hexdigest() == checksum, f'Archive source changed: {relative}'

verification = (ROOT / 'build/verification/latest-passed.txt').read_text().strip()
quality = (ROOT / 'build/quality/latest-passed.txt').read_text().strip()
for run, suites in [(verification, ['runtime-summary.json', 'ui-summary.json']), (quality, ['summary.json'])]:
    for suite in suites:
        summary = json.loads((ROOT / run / suite).read_text())
        assert summary['passedTests'] > 0 and summary['failedTests'] == 0 and summary['skippedTests'] == 0, (run, suite)
measurements = json.loads((ROOT / 'reports/measurements.json').read_text())
latest_run = next(r for r in reversed(measurements['runs']) if r['path'] == verification)
for relative, checksum in latest_run['sourceSHA256'].items():
    assert hashlib.sha256((ROOT / relative).read_bytes()).hexdigest() == checksum, f'Acceptance source changed: {relative}'

models = {}
with zipfile.ZipFile(args.ipa) as ipa:
    entries = ipa.infolist()
    assert len({e.filename for e in entries}) == len(entries), 'Duplicate ZIP paths'
    assert all(not Path(e.filename).is_absolute() and '..' not in Path(e.filename).parts for e in entries)
    app_infos = [e.filename for e in entries if e.filename.startswith('Payload/') and e.filename.count('/') == 2 and e.filename.endswith('.app/Info.plist')]
    assert len(app_infos) == 1
    app_root = app_infos[0].removesuffix('Info.plist')
    info = plistlib.loads(ipa.read(app_infos[0]))
    assert info['CFBundleIdentifier'] == 'studio.deviceai.iphone'
    assert info['CFBundleVersion'] == archive['build']
    assert info['CFBundleShortVersionString'] == archive['version']
    if archive.get('backgroundProcessing'):
        assert 'processing' in info.get('UIBackgroundModes', [])
        assert 'studio.deviceai.iphone.inference.*' in info.get('BGTaskSchedulerPermittedIdentifiers', [])
    extensions = [e.filename for e in entries if e.filename.startswith(app_root + 'Extensions/') and e.filename.endswith('.appex/Info.plist')]
    assert len(extensions) == 1
    extension = plistlib.loads(ipa.read(extensions[0]))
    assert extension['CFBundleIdentifier'] == 'studio.deviceai.iphone.models'
    assert extension['CFBundleVersion'] == info['CFBundleVersion']
    for relative, resource in archive.get('phonemizerResources', {}).items():
        data = ipa.read(app_root + relative)
        assert len(data) == resource['bytes'] and hashlib.sha256(data).hexdigest() == resource['sha256'], relative
    if places := archive.get('photoPlacesResource'):
        data = ipa.read(app_root + 'PhotoPlaces.tsv')
        assert info.get('NSPhotoLibraryUsageDescription')
        assert len(data) == places['bytes'] and hashlib.sha256(data).hexdigest() == places['sha256']
    for name, byte_count in archive['models'].items():
        prefix = app_root + 'Models/' + name + '/'
        manifest = json.loads(ipa.read(prefix + 'conversion.json'))
        local_manifest = json.loads((ROOT / 'Models' / name / 'conversion.json').read_text())
        assert manifest == local_manifest, f'Manifest changed: {name}'
        total = 0
        for relative, asset in manifest['files'].items():
            assert not Path(relative).is_absolute() and '..' not in Path(relative).parts
            entry = ipa.getinfo(prefix + relative)
            assert not stat.S_ISLNK(entry.external_attr >> 16), entry.filename
            assert entry.file_size == asset['bytes'], entry.filename
            checksum = hashlib.sha256()
            with ipa.open(entry) as stream:
                for chunk in iter(lambda: stream.read(8 * 1024 * 1024), b''):
                    checksum.update(chunk)
            assert checksum.hexdigest() == asset['sha256'], entry.filename
            total += entry.file_size
        assert total == byte_count, name
        models[name] = total
    packaged_models = {e.filename[len(app_root + 'Models/'):].split('/')[0] for e in entries if e.filename.startswith(app_root + 'Models/') and e.filename != app_root + 'Models/'}
    assert packaged_models == set(models), packaged_models
    payload_bytes = sum(e.file_size for e in entries if e.filename.startswith('Payload/'))
    assert payload_bytes < 4_000_000_000, 'Main app exceeds 4 GB'

record = dict(version=info['CFBundleShortVersionString'], build=info['CFBundleVersion'],
              ipaBytes=args.ipa.stat().st_size, payloadBytes=payload_bytes, models=models,
              verification=verification, quality=quality, archiveValidation=str(args.archive_validation))
if archive.get('backgroundProcessing'): record['backgroundProcessing'] = True
destination = ROOT / 'reports/package-validation.json'
destination.write_text(json.dumps(record, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(record, ensure_ascii=False, indent=2))
