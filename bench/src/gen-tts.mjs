#!/usr/bin/env node
// Synthesize data/dictation/clips.jsonl into data/dictation/audio/<id>.m4a with 6 rotating voices (fal: Kokoro open weights + MiniMax).
// Needs FAL_KEY. Resumable: existing files are skipped. Voice per clip is recorded in data/dictation/audio/voices.json.
import { readFileSync, writeFileSync, existsSync, mkdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
const ROOT = new URL('../', import.meta.url).pathname;
const KEY = process.env.FAL_KEY; if (!KEY) throw new Error('set FAL_KEY');
const VOICES = [
  { id: 'kokoro-af_heart', ep: 'fal-ai/kokoro/american-english', body: t => ({ prompt: t, voice: 'af_heart' }) },
  { id: 'kokoro-bm_george', ep: 'fal-ai/kokoro/british-english', body: t => ({ prompt: t, voice: 'bm_george' }) },
  { id: 'minimax-Wise_Woman', ep: 'fal-ai/minimax/speech-02-hd', body: t => ({ text: t, voice_setting: { voice_id: 'Wise_Woman', speed: 1 } }) },
  { id: 'kokoro-am_michael', ep: 'fal-ai/kokoro/american-english', body: t => ({ prompt: t, voice: 'am_michael' }) },
  { id: 'kokoro-bf_emma', ep: 'fal-ai/kokoro/british-english', body: t => ({ prompt: t, voice: 'bf_emma' }) },
  { id: 'minimax-Deep_Voice_Man', ep: 'fal-ai/minimax/speech-02-hd', body: t => ({ text: t, voice_setting: { voice_id: 'Deep_Voice_Man', speed: 1 } }) },
];
const clips = readFileSync(`${ROOT}data/dictation/clips.jsonl`, 'utf8').trim().split('\n').map(JSON.parse);
mkdirSync(`${ROOT}data/dictation/audio`, { recursive: true });
const vf = `${ROOT}data/dictation/audio/voices.json`;
const voices = existsSync(vf) ? JSON.parse(readFileSync(vf, 'utf8')) : {};
let i = 0;
await Promise.all(Array.from({ length: 6 }, async () => {
  while (i < clips.length) {
    const k = i++, c = clips[k], v = VOICES[k % VOICES.length], out = `${ROOT}data/dictation/audio/${c.id}.m4a`;
    if (existsSync(out)) continue;
    const res = await fetch(`https://fal.run/${v.ep}`, { method: 'POST', headers: { Authorization: `Key ${KEY}`, 'Content-Type': 'application/json' }, body: JSON.stringify(v.body(c.text)) });
    if (!res.ok) { console.error(c.id, res.status, (await res.text()).slice(0, 200)); continue; }
    const url = (await res.json()).audio.url;
    const tmp = `/tmp/nb-${c.id}`; writeFileSync(tmp, Buffer.from(await (await fetch(url)).arrayBuffer()));
    // 48 kHz mono AAC, like a Mac mic recording; 0.4 s of silence on both ends like a push-to-talk clip.
    execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-i', tmp, '-af', 'adelay=400|400,apad=pad_dur=0.4', '-ac', '1', '-ar', '48000', '-c:a', 'aac', '-b:a', '96k', out]);
    voices[c.id] = v.id; console.log(c.id, v.id);
  }
}));
writeFileSync(vf, JSON.stringify(Object.fromEntries(Object.entries(voices).sort()), null, 1));
