"""Promote the numerically checked research conversion into the bundled sticker mode.

The executed conversion script and its SHA stay unchanged; no new conversion is claimed.
"""
from pathlib import Path
import hashlib
import json

root = Path(__file__).resolve().parents[1]
research = root / 'Models/Benchmarks/pinhole-m-fp16'
production = root / 'Models/pinhole-m-fp16'
source = research if research.exists() else production
manifest = json.loads((source / 'conversion.json').read_text())
assert manifest['originalRevision'] == 'b7a6e42ec47f92019079562850339aeac7407ac8'
assert hashlib.sha256((root / 'scripts/convert_pinhole.py').read_bytes()).hexdigest() == manifest['conversionScriptSHA256']
assert len(manifest['validation']) == 20 and all(x['passed'] for x in manifest['validation'])
for name, asset in manifest['files'].items():
    path = source / name
    assert path.stat().st_size == asset['bytes']
    assert hashlib.file_digest(path.open('rb'), 'sha256').hexdigest() == asset['sha256']
if source == research:
    assert not production.exists(), 'Do not replace an existing deployment implicitly'
    research.rename(production)
manifest['benchmarkOnly'] = False
manifest['deployment'] = dict(mode='sticker', resolution=256, promotedFromResearch=True,
                              nativeComputeUnits='CPU_ONLY', iphoneTiming='not measured')
(production / 'conversion.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
print('Verified complete bundled resources:', sum(x['bytes'] for x in manifest['files'].values()))
