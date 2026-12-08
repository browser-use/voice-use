#!/usr/bin/env node
// usage: node bench/run.mjs <dictation|earnings|latency> [models...]   (default: every API model in providers.mjs)
// Sends each clip with its dictionary as keyterms / prompt: data/dictation/vocab.json for every dictation clip,
// the per-call keyword list (with distractors) for earnings clips.
// dictation / earnings: 4 clips in flight per model, all models at once (accuracy only).
// latency: the first 12 dictation clips, one call at a time, one model at a time (clean timing).
// Resumable: results/raw/<set>/<model>/<clip>.json that exist are skipped.
import { readFileSync, writeFileSync, existsSync, mkdirSync, readdirSync, appendFileSync } from 'node:fs';
import { MODELS, retry, secs } from './providers.mjs';
const ROOT = new URL('../', import.meta.url).pathname;
const [set, ...only] = process.argv.slice(2);
if (!['dictation', 'earnings', 'latency'].includes(set)) throw new Error('usage: run.mjs <dictation|earnings|latency> [models...]');
const track = set === 'latency' ? 'dictation' : set;
const global = existsSync(`${ROOT}data/${track}/vocab.json`) ? JSON.parse(readFileSync(`${ROOT}data/${track}/vocab.json`, 'utf8')) : [];
let clips = readFileSync(`${ROOT}data/${track}/clips.jsonl`, 'utf8').trim().split('\n').map(l => JSON.parse(l))
  .map(c => ({ id: c.id, file: `${ROOT}data/${track}/audio/${c.id}.m4a`, terms: c.vocab ?? global }));
if (set === 'latency') clips = clips.slice(0, 12);
const conc = set === 'latency' ? 1 : 4;
const models = Object.keys(MODELS).filter(k => !MODELS[k].local && (!only.length || only.includes(k)));
const unknown = only.filter(k => !MODELS[k]); if (unknown.length) throw new Error(`unknown model(s): ${unknown}`);
let done = 0, failed = 0; const total = models.length * clips.length;
const each = set === 'latency' ? async f => { for (const k of models) await f(k); } : f => Promise.all(models.map(f));
await each(async k => {
  const dir = `${ROOT}results/raw/${set}/${k}`; mkdirSync(dir, { recursive: true });
  let next = 0;
  await Promise.all(Array.from({ length: conc }, async () => {
    while (next < clips.length) {
      const c = clips[next++], out = `${dir}/${c.id}.json`;
      if (existsSync(out)) { done++; continue; }
      try {
        const r = await retry(() => MODELS[k].run(c.file, c.terms));
        writeFileSync(out, JSON.stringify({ model: k, clip: c.id, secs: secs(c.file), ms: Math.round(r.ms), usd: r.usd ?? null, text: r.text }, null, 1));
      } catch (e) { failed++; appendFileSync(`${ROOT}results/errors.jsonl`, JSON.stringify({ model: k, clip: c.id, err: String(e.message).slice(0, 300) }) + '\n'); }
      if (++done % 50 === 0) process.stderr.write(`${done}/${total} (${failed} failed)\n`);
    }
  }));
});
console.log(`${done}/${total} done, ${failed} failed`);
