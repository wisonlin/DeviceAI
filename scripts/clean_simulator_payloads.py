"""Remove only DeviceAI's uninstalled simulator app payloads, never app data."""
import argparse
import datetime
import json
from pathlib import Path
import plistlib
import shutil
import uuid

parser = argparse.ArgumentParser()
parser.add_argument('--simulator', required=True)
args = parser.parse_args()
identifier = str(uuid.UUID(args.simulator)).upper()
root = Path.home() / 'Library/Developer/CoreSimulator/Devices' / identifier
dead = root / 'data/Library/Caches/com.apple.containermanagerd/Dead'
before = shutil.disk_usage(Path.cwd()).free
removed = []
for app in dead.glob('temp.*/*/DeviceAI.app'):
    if app.is_symlink() or not (app / 'Info.plist').is_file():
        continue
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') != 'studio.deviceai.iphone':
        continue
    removed.append(dict(path=str(app), build=info.get('CFBundleVersion')))
    shutil.rmtree(app)
print(json.dumps(dict(at=datetime.datetime.now().astimezone().isoformat(),
    removed=removed, freeBytesBefore=before, freeBytesAfter=shutil.disk_usage(Path.cwd()).free), indent=2))
