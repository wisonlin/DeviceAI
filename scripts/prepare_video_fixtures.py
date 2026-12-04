"""Public CC video fixtures: download originals and convert to iPhone-playable MP4."""
from pathlib import Path
import hashlib, json, subprocess, requests
from urllib.parse import urlencode
ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'build/quality/videos'
OUT.mkdir(parents=True, exist_ok=True)
saved = OUT / 'sources.json'
if saved.exists():
    cached = json.loads(saved.read_text())
    if {r['id'] for r in cached} == {'kosys-ja','mcdc-zh','sintel-en'} and all((OUT/r['file']).is_file() and hashlib.sha256((OUT/r['file']).read_bytes()).hexdigest()==r['sha256'] for r in cached):
        print('REUSED three verified public videos')
        raise SystemExit(0)
records = []
for key, title, length in [
    ('kosys-ja', 'こうしす！15秒CM.webm', None),
    ('mcdc-zh', 'MCDC Onboarding "Ask me Anything" session - Mandarin.webm', 45),
]:
    query = urlencode(dict(action='query', format='json', prop='imageinfo',
        iiprop='url|extmetadata', titles='File:' + title), safe=':|')
    data = json.loads(subprocess.check_output(['curl', '-sSL', '--fail', '--retry', '2', '--max-time', '120',
        'https://commons.wikimedia.org/w/api.php?' + query]))
    (OUT / (key + '-source.json')).write_text(json.dumps(data, ensure_ascii=False, indent=2))
    info = next(iter(data['query']['pages'].values()))['imageinfo'][0]
    original = OUT / (key + '.webm')
    if not original.exists():
        subprocess.run(['curl', '-sSL', '--fail', '--retry', '2', '--max-time', '300',
            info['url'], '-o', str(original)], check=True)
    output = OUT / (key + '.mp4')
    if not output.exists():
        args = ['ffmpeg', '-y', '-i', str(original)]
        if length: args += ['-t', str(length)]
        subprocess.run(args + ['-vf', 'scale=640:-2', '-c:v', 'libx264', '-preset', 'fast', '-c:a', 'aac', '-b:a', '192k', str(output)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    records.append(dict(id=key, file=output.name, original=original.name, source=info['descriptionurl'],
        license=info['extmetadata'].get('LicenseShortName', {}).get('value'),
        author=info['extmetadata'].get('Artist', {}).get('value'),
        originalSHA256=hashlib.sha256(original.read_bytes()).hexdigest(),
        sha256=hashlib.sha256(output.read_bytes()).hexdigest(), kind='real-video', trimSeconds=length))
    (OUT / 'sources.json').write_text(json.dumps(records, ensure_ascii=False, indent=2))
    print('READY', key, flush=True)

trailer = OUT / 'sintel-trailer-en.mp4'
url = 'https://download.blender.org/durian/trailer/sintel_trailer-480p.mp4'
if not trailer.exists():
    subprocess.run(['curl','-sSL','--fail','--retry','2','--max-time','180',url,'-o',str(trailer)],check=True)
records.append(dict(id='sintel-en',file=trailer.name,source='https://durian.blender.org/about/',downloadURL=url,
    license='CC BY 3.0',author='(c) copyright Blender Foundation | durian.blender.org',
    sha256=hashlib.sha256(trailer.read_bytes()).hexdigest(),kind='real-video',trimSeconds=None))
saved.write_text(json.dumps(records,ensure_ascii=False,indent=2))
