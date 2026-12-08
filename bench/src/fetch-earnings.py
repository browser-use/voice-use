# Builds the "earnings" track from argmaxinc/contextual-earnings22 (real earnings-call speech, human references,
# per-clip entity list + a per-call keyword list with distractors). The audio is not redistributed here:
# this script downloads the test split from Hugging Face and cuts the same 60 clips every time.
# usage: uv run --no-project --with pyarrow python src/fetch-earnings.py
import json, os, subprocess, urllib.request, collections, pyarrow.parquet as pq
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
SRC = 'https://huggingface.co/datasets/argmaxinc/contextual-earnings22/resolve/main/data/test-00000-of-00001.parquet'
cache = os.path.join(ROOT, '.cache', 'ce22-test.parquet')
os.makedirs(os.path.dirname(cache), exist_ok=True)
if not os.path.exists(cache): urllib.request.urlretrieve(SRC, cache)
t = pq.read_table(cache)
rows = t.drop(['audio']).to_pylist()
# Selection: not flagged, at least 2 entities in the clip, at most 2 clips per call, first 60 by file id.
per, pick = collections.Counter(), []
for i in sorted(range(len(rows)), key=lambda i: (rows[i]['file_id'].split('_')[0], int(''.join(ch for ch in rows[i]['file_id'].split('chunk')[1] if ch.isdigit()) or 0))):
    r = rows[i]; call = r['file_id'].split('_')[0]
    if r['is_flagged'] or len(r['dictionary']) < 2 or per[call] >= 2: continue
    per[call] += 1; pick.append(i)
pick = pick[:60]
out = os.path.join(ROOT, 'data', 'earnings'); os.makedirs(os.path.join(out, 'audio'), exist_ok=True)
with open(os.path.join(out, 'clips.jsonl'), 'w') as f:
    for n, i in enumerate(pick, 1):
        r = rows[i]; cid = f'e{n:02d}'
        wav = os.path.join(out, 'audio', cid + '.wav'); m4a = wav[:-4] + '.m4a'
        if not os.path.exists(m4a):
            open(wav, 'wb').write(t.column('audio')[i].as_py()['bytes'])
            subprocess.run(['ffmpeg', '-y', '-loglevel', 'error', '-i', wav, '-ac', '1', '-ar', '48000', '-c:a', 'aac', '-b:a', '96k', m4a], check=True); os.remove(wav)
        f.write(json.dumps({'id': cid, 'source': r['file_id'], 'text': r['text'], 'names': r['dictionary'], 'vocab': r['keywords']}) + '\n')
print(len(pick), 'clips from', len(per), 'calls ->', out)
