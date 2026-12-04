"""Download pinned CC-BY-4.0 FLEURS human speech; preserve references and provenance."""
import hashlib
import json
from pathlib import Path
from huggingface_hub import get_hf_file_metadata
import pyarrow.parquet as pq
from download_weights import download

ROOT = Path(__file__).resolve().parents[1]
output = ROOT / 'build/quality/fleurs'
output.mkdir(parents=True, exist_ok=True)
metadata = json.loads((ROOT / 'build/quality/fleurs-parquets.json').read_text())
samples = []
for config, language in [('cmn_hans_cn', 'zh'), ('ja_jp', 'ja'), ('en_us', 'en')]:
    saved = output / 'samples.json'
    existing = json.loads(saved.read_text()) if saved.exists() else []
    cached = [s for s in existing if s['id'].startswith(config + '-')]
    if len(cached) == 3 and all(hashlib.sha256((output / s['audio']).read_bytes()).hexdigest() == s['sha256'] for s in cached):
        samples.extend(cached)
        print('REUSED', config, flush=True)
        continue
    entry = next(f for f in metadata['parquet_files'] if f['config'] == config and f['split'] == 'test')
    revision = get_hf_file_metadata(entry['url']).commit_hash
    filename = config + '/test/0000.parquet'
    path = download('google/fleurs', revision, filename, 6, repo_type='dataset')
    table = pq.read_table(path)
    for row in table.slice(0, 3).to_pylist():
        raw = row['audio']['bytes']
        name = config + '-' + str(row['id']) + '.wav'
        (output / name).write_bytes(raw)
        samples.append(dict(id=config + '-' + str(row['id']), language=language, audio=name,
            reference=row.get('raw_transcription', row['transcription']),
            source='https://huggingface.co/datasets/google/fleurs', revision=revision,
            parquetPath=filename, sha256=hashlib.sha256(raw).hexdigest(), license='CC-BY-4.0',
            kind='real-human-read-speech'))
    (output / 'samples.json').write_text(json.dumps(samples, ensure_ascii=False, indent=2))
    print('EXTRACTED', config, len(samples), flush=True)
