#!/usr/bin/env node
// usage: node bench/score.mjs  -> results/leaderboard.json + results/leaderboard.md
// Ranks by name error rate pooled over both tracks (dictation + earnings), ties broken by WER.
// Name error rate: share of dictionary names in the reference that the model did not spell exactly
// (case-insensitive, word-bounded). WER: word-level, punctuation and case ignored. Latency: wall time of
// one API call per clip (upload included), p50 over the 60 clips, measured from one server; apps marked * are
// timed differently (see README).
import { readFileSync, writeFileSync, readdirSync, existsSync } from 'node:fs';
import { MODELS } from './providers.mjs';
const ROOT = new URL('../', import.meta.url).pathname;
const TRACKS = ['dictation', 'earnings'];
const vocab = JSON.parse(readFileSync(`${ROOT}data/dictation/vocab.json`, 'utf8'));
const clips = {};
for (const t of TRACKS) if (existsSync(`${ROOT}data/${t}/clips.jsonl`)) for (const l of readFileSync(`${ROOT}data/${t}/clips.jsonl`, 'utf8').trim().split('\n')) { const c = JSON.parse(l); clips[c.id] = { ...c, track: t }; }
const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const count = (t, n) => (t.match(new RegExp(`(?<![\\p{L}\\p{N}-])${esc(n)}(?![\\p{L}\\p{N}-]|\\.\\p{N})`, 'giu')) || []).length;
// Longest names first, and a name inside a longer listed name ("Imogen" in "Imogen Featherstonhaugh") is not counted twice.
const sorted = [...vocab].sort((a, b) => b.length - a.length);
function targets(c) { if (c.names) return Object.entries(c.names.reduce((m, n) => (m[n] = count(c.text, n) || 1, m), {})); let r = c.text; const out = []; for (const n of sorted) { const c = count(r, n); if (c) { out.push([n, c]); r = r.replace(new RegExp(`(?<![\\p{L}\\p{N}-])${esc(n)}(?![\\p{L}\\p{N}-])`, 'giu'), ' '); } } return out; }
const words = s => s.toLowerCase().replace(/(\d),(\d)/g, '$1$2').replace(/[^\p{L}\p{N}\s]+/gu, ' ').split(/\s+/).filter(Boolean);
function ed(r, h) { let p = Array.from({ length: h.length + 1 }, (_, j) => j); for (let i = 1; i <= r.length; i++) { const c = [i]; for (let j = 1; j <= h.length; j++) c[j] = Math.min(p[j] + 1, c[j - 1] + 1, p[j - 1] + (r[i - 1] === h[j - 1] ? 0 : 1)); p = c; } return p[h.length]; }
const q = (xs, p) => { const s = [...xs].sort((a, b) => a - b); if (!s.length) return null; const i = (s.length - 1) * p, lo = Math.floor(i), hi = Math.ceil(i); return s[lo] + (s[hi] - s[lo]) * (i - lo); };
const labelOf = (k, dir) => MODELS[k]?.label ?? (existsSync(`${dir}/LABEL`) ? readFileSync(`${dir}/LABEL`, 'utf8').trim() : k);
const vocabOf = (k, dir) => MODELS[k]?.vocab ?? (existsSync(`${dir}/VOCAB`) ? readFileSync(`${dir}/VOCAB`, 'utf8').trim() : '?');
const load = (set, k) => { const d = `${ROOT}results/raw/${set}/${k}`; return existsSync(d) ? readdirSync(d).filter(f => f.endsWith('.json')).map(f => JSON.parse(readFileSync(`${d}/${f}`, 'utf8'))).filter(r => clips[r.clip]) : []; };
function acc(rs) {
  let exp = 0, miss = 0, we = 0, wn = 0; const missed = {};
  for (const r of rs) {
    const c = clips[r.clip];
    for (const [n, k] of targets(c)) { const got = Math.min(count(r.text || '', n), k); exp += k; miss += k - got; if (k - got) missed[n] = (missed[n] || 0) + k - got; }
    const rw = words(c.text); we += ed(rw, words(r.text || '')); wn += rw.length;
  }
  return { clips: rs.length, expected: exp, missed: miss, nameErr: exp ? miss / exp : null, wer: wn ? we / wn : null, missedNames: missed };
}
const models = new Set(); for (const t of TRACKS) if (existsSync(`${ROOT}results/raw/${t}`)) readdirSync(`${ROOT}results/raw/${t}`).forEach(k => models.add(k));
const rows = [];
for (const k of [...models].sort()) {
  const dir = `${ROOT}results/raw/dictation/${k}`;
  const per = Object.fromEntries(TRACKS.map(t => [t, load(t, k)]));
  const all = TRACKS.flatMap(t => per[t]); if (!all.length) continue;
  const lat = load('latency', k).filter(r => r.ms != null);
  const latSrc = lat.length ? lat : per.dictation.filter(r => r.ms != null);
  const usd = all.filter(r => typeof r.usd === 'number' && r.usd > 0);
  const o = acc(all);
  rows.push({ model: k, label: labelOf(k, existsSync(dir) ? dir : `${ROOT}results/raw/earnings/${k}`), vocab: vocabOf(k, existsSync(dir) ? dir : `${ROOT}results/raw/earnings/${k}`),
    complete: TRACKS.every(t => per[t].length === Object.values(clips).filter(c => c.track === t).length),
    ...o, dictation: acc(per.dictation), earnings: acc(per.earnings),
    p50: q(latSrc.map(r => r.ms), 0.5), p95: q(latSrc.map(r => r.ms), 0.95), latency: lat.length ? 'sequential' : MODELS[k] ? 'under load' : 'own',
    usdPerHour: MODELS[k]?.price ?? (usd.length ? usd.reduce((a, r) => a + r.usd, 0) / usd.reduce((a, r) => a + r.secs, 0) * 3600 : (k.startsWith('apple') ? 0 : null)),
    worst: Object.entries(o.missedNames).sort((a, b) => b[1] - a[1]).slice(0, 6).map(([n, c]) => `${n} x${c}`) });
}
rows.sort((a, b) => (b.complete - a.complete) || a.nameErr - b.nameErr || a.wer - b.wer);
for (const r of rows) delete r.missedNames, delete r.dictation.missedNames, delete r.earnings.missedNames;
writeFileSync(`${ROOT}results/leaderboard.json`, JSON.stringify(rows, null, 1));
const pct = x => x == null ? '-' : (100 * x).toFixed(1) + '%';
let md = `| # | Model | Dictionary | Name errors | Names: dictation | Names: earnings | WER | p50 latency | $/hour |\n|---|---|---|---|---|---|---|---|---|\n`;
rows.forEach((r, i) => md += `| ${i + 1} | ${r.label}${r.complete ? '' : ' (partial)'} | ${r.vocab} | **${pct(r.nameErr)}** | ${pct(r.dictation.nameErr)} | ${pct(r.earnings.nameErr)} | ${pct(r.wer)} | ${r.p50 != null ? (r.p50 / 1000).toFixed(2) + ' s' + (r.latency === 'under load' ? '*' : '') : '-'} | ${r.usdPerHour == null ? '-' : r.usdPerHour === 0 ? 'free' : '$' + r.usdPerHour.toFixed(2)} |\n`);
md += `\n\\* latency measured with all models running at once, not comparable. API models: one call at a time, 12 dictation clips. Apple: on-device, M4.\n`;
writeFileSync(`${ROOT}results/leaderboard.md`, md); console.log(md);
