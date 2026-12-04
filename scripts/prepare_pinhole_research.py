"""Fetch or check only pinned original inputs for the Pinhole research scripts."""
import argparse
import hashlib
import json
import urllib.parse
import urllib.request
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
RAW=ROOT/'build/image-research'
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--check-only',action='store_true')
args=parser.parse_args()
files=json.loads((ROOT/'reports/pinhole-source-files.json').read_text())
for relative,expected in files.items():
    path=ROOT/relative
    assert path.resolve().is_relative_to(RAW.resolve()), 'Research inputs must stay inside the project research directory'
    def valid():
        return path.is_file() and path.stat().st_size==expected['bytes'] and hashlib.file_digest(path.open('rb'),'sha256').hexdigest()==expected['sha256']
    if not valid():
        assert not args.check_only, f'Missing or changed original input: {relative}'
        path.parent.mkdir(parents=True,exist_ok=True)
        url='https://huggingface.co/'+expected['repository']+'/resolve/'+expected['revision']+'/'+urllib.parse.quote(expected['sourceFile'],safe='/')
        temporary=path.with_suffix(path.suffix+'.partial')
        with urllib.request.urlopen(url,timeout=60) as response,temporary.open('wb') as output:
            while chunk:=response.read(1024*1024):output.write(chunk)
        assert temporary.stat().st_size==expected['bytes']
        assert hashlib.file_digest(temporary.open('rb'),'sha256').hexdigest()==expected['sha256']
        temporary.replace(path)
    print('Verified',relative,expected['bytes'])
(RAW/'source-checksums.json').write_text(json.dumps(files,ensure_ascii=False,indent=2)+'\n')
