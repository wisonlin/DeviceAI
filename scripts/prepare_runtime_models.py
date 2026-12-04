"""Stage verified optional test models inside this project, never in a user's library."""
import hashlib
import json
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
source = ROOT / 'Models/sdxl-base'
manifest_file = source / 'installed-conversion.json'
manifest = json.loads(manifest_file.read_text())
assert manifest['convertedLocally']
assert manifest['originalRevision'] == '462165984030d82259a11f4367a4eed129e94a7b'
destination = ROOT / 'build/RuntimeModels/sdxl-base'
destination.mkdir(parents=True, exist_ok=True)
for relative, asset in manifest['files'].items():
    assert not Path(relative).is_absolute() and '..' not in Path(relative).parts
    target = destination / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    if relative == 'LICENSE.md':
        data = (ROOT / 'Resources/Licenses/SDXL-Model.txt').read_bytes().split(b'\n\n', 1)[1]
        assert len(data) == asset['bytes'] and hashlib.sha256(data).hexdigest() == asset['sha256']
        if not target.exists() or target.read_bytes() != data: target.write_bytes(data)
    else:
        original = source / 'Resources' / relative
        assert original.stat().st_size == asset['bytes'], relative
        assert hashlib.file_digest(original.open('rb'), 'sha256').hexdigest() == asset['sha256'], relative
        if target.exists() and not os.path.samefile(original, target): target.unlink()
        if not target.exists(): os.link(original, target)
(destination / 'conversion.json').write_bytes(manifest_file.read_bytes())
print(json.dumps(dict(model='sdxl-base', source=str(source.relative_to(ROOT)), staged=str(destination.relative_to(ROOT)),
    files=len(manifest['files']), bytes=sum(a['bytes'] for a in manifest['files'].values()), checksumsVerified=True), indent=2))
