// STT providers. Keys come from the environment (.env): ELEVENLABS_API_KEY, OPENROUTER_API_KEY, FAL_KEY.
// Each provider: async (file, terms) -> { text, ms, usd, raw? }. `ms` = wall time of the HTTP call(s),
// upload included (what a client feels). `usd` = billed cost when the API reports it, else list price.
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const need = k => { const v = process.env[k]; if (!v) throw new Error(`set ${k} in .env`); return v; };
const ELKEY = () => need('ELEVENLABS_API_KEY');
const FALKEY = () => need('FAL_KEY');
const ORKEY = () => need('OPENROUTER_API_KEY');

export const secs = f => +execFileSync('ffprobe', ['-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', f]).toString().trim();
const now = () => performance.now();

async function retry(fn, tries = 3) {
  for (let i = 0; ; i++) {
    try { return await fn(); } catch (e) {
      if (i + 1 >= tries || !/(429|500|502|503|504|ECONNRESET|fetch failed|timeout|overloaded)/i.test(String(e.message))) throw e;
      await new Promise(r => setTimeout(r, 3000 * (i + 1)));
    }
  }
}

// ---------- ElevenLabs Scribe: the same form fields the app sends ----------
function scribe(model) {
  return async (file, terms = []) => {
    const fd = new FormData();
    fd.append('model_id', model);
    fd.append('file', new Blob([readFileSync(file)], { type: 'audio/mp4' }), 'voice.m4a');
    fd.append('tag_audio_events', 'false');
    fd.append('no_verbatim', 'true');
    fd.append('timestamps_granularity', 'none');
    for (const t of terms) fd.append('keyterms', t);
    const t0 = now();
    const res = await fetch('https://api.elevenlabs.io/v1/speech-to-text', { method: 'POST', body: fd, redirect: 'error', headers: { 'xi-api-key': ELKEY() } , signal: AbortSignal.timeout(90_000) });
    const body = await res.text();
    const ms = now() - t0;
    if (!res.ok) throw new Error(`elevenlabs ${res.status} ${body.slice(0, 300)}`);
    const d = secs(file);
    // elevenlabs.io/pricing/api (2026-12-07): batch Scribe v2/v3 $0.20/h on every plan, keyterms +$0.05/h, per second.
    return { text: (JSON.parse(body).text || '').trim(), ms, usd: d / 3600 * (0.20 + (terms.length ? 0.05 : 0)) };
  };
}

// ---------- fal (sync endpoint, audio inline as data URI: upload counted in latency) ----------
const dataUri = (file, mime = 'audio/mp4') => `data:${mime};base64,${readFileSync(file).toString('base64')}`;
const mp3Uri = file => `data:audio/mpeg;base64,${execFileSync('ffmpeg', ['-loglevel', 'error', '-i', file, '-ac', '1', '-ar', '16000', '-b:a', '48k', '-f', 'mp3', 'pipe:1'], { maxBuffer: 1 << 28 }).toString('base64')}`;
async function fal(endpoint, input) {
  const t0 = now();
  const res = await fetch(`https://fal.run/${endpoint}`, { method: 'POST', headers: { Authorization: `Key ${FALKEY()}`, 'Content-Type': 'application/json' }, body: JSON.stringify(input) , signal: AbortSignal.timeout(90_000) });
  const body = await res.text();
  const ms = now() - t0;
  if (!res.ok) throw new Error(`fal ${endpoint} ${res.status} ${body.slice(0, 300)}`);
  return { j: JSON.parse(body), ms };
}

// ---------- OpenRouter chat with input_audio (LLM-style ASR; prompt carries the vocabulary) ----------
export const PROMPT = (terms) =>
  `Transcribe this voice dictation exactly as spoken, in English. Output only the transcript text: no quotes, no preamble, no notes. ` +
  `Write clean dictation: drop filler sounds (um, uh) and false starts, keep every real word. Use normal punctuation and capitalization.` +
  (terms.length ? `\nThe speaker often says these names and terms; when you hear one, spell it exactly like this: ${terms.join(', ')}.` : '');

async function openrouter(model, file, terms, fmt = 'mp3', extra = {}) {
  let audio = readFileSync(file), format = 'm4a';
  if (fmt !== 'm4a') { audio = execFileSync('ffmpeg', ['-loglevel', 'error', '-i', file, '-ac', '1', '-ar', '16000', '-b:a', '48k', '-f', fmt, 'pipe:1'], { maxBuffer: 1 << 28 }); format = fmt; }
  const body = {
    model, temperature: 0, usage: { include: true }, ...extra,
    messages: [{ role: 'user', content: [{ type: 'text', text: PROMPT(terms) }, { type: 'input_audio', input_audio: { data: audio.toString('base64'), format } }] }],
  };
  const t0 = now();
  const res = await fetch('https://openrouter.ai/api/v1/chat/completions', { method: 'POST', headers: { Authorization: `Bearer ${ORKEY()}`, 'Content-Type': 'application/json' }, body: JSON.stringify(body) , signal: AbortSignal.timeout(90_000) });
  const txt = await res.text();
  const ms = now() - t0;
  if (!res.ok) throw new Error(`openrouter ${model} ${res.status} ${txt.slice(0, 300)}`);
  const j = JSON.parse(txt);
  if (j.error) throw new Error(`openrouter ${model} ${JSON.stringify(j.error).slice(0, 300)}`);
  let text = (j.choices?.[0]?.message?.content || '').trim();
  text = text.replace(/^```\w*\n?|\n?```$/g, '').replace(/^(transcript|transcription)\s*:\s*/i, '').trim();
  return { text, ms, usd: j.usage?.cost ?? null, provider: j.provider };
}


// ---------- OpenRouter speech-to-text endpoint (/audio/transcriptions): dedicated ASR models ----------
// Vocabulary: keyterms where the provider takes them (MAI), else the documented free-text prompt/context.
async function orstt(model, file, extra = {}) {
  const data = execFileSync('ffmpeg', ['-loglevel', 'error', '-i', file, '-ac', '1', '-ar', '16000', '-b:a', '48k', '-f', 'mp3', 'pipe:1'], { maxBuffer: 1 << 28 }).toString('base64');
  const t0 = now();
  const res = await fetch('https://openrouter.ai/api/v1/audio/transcriptions', { method: 'POST', headers: { Authorization: `Bearer ${ORKEY()}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ model, input_audio: { data, format: 'mp3' }, language: 'en', temperature: 0, ...extra , signal: AbortSignal.timeout(90_000) }) });
  const txt = await res.text();
  const ms = now() - t0;
  if (!res.ok) throw new Error(`openrouter-stt ${model} ${res.status} ${txt.slice(0, 300)}`);
  const j = JSON.parse(txt);
  return { text: (j.text || '').trim(), ms, usd: j.usage?.cost ?? null, provider: 'openrouter-stt' };
}
const local = () => { throw new Error('local model: run bench/local/run_local.py on a Mac'); };

// Whisper's prompt window is 224 tokens: as many of the terms as fit (~150 words of names).
const whisperPrompt = terms => { let s = ''; for (const t of terms) { if ((s + t).length > 600) break; s += (s ? ', ' : '') + t; } return s; };

export const MODELS = {
  'scribe-v2+keyterms': { label: 'ElevenLabs Scribe v2 + keyterms', vocab: 'keyterms', run: scribe('scribe_v2'), price: 0.25 },
  'scribe-v2': { label: 'ElevenLabs Scribe v2, no keyterms', vocab: 'none', run: (f) => scribe('scribe_v2')(f, []), price: 0.20 },
  'scribe-v3+keyterms': { label: 'ElevenLabs Scribe v3 + keyterms', vocab: 'keyterms', run: scribe('scribe_v3'), price: 0.25 },
  'scribe-v3': { label: 'ElevenLabs Scribe v3, no keyterms', vocab: 'none', run: (f) => scribe('scribe_v3')(f, []), price: 0.20 },
  'whisper-v3-fal': { label: 'Whisper large-v3 (fal wizper)', vocab: 'none', price: 0.36,
    run: async (f) => { const { j, ms } = await fal('fal-ai/wizper', { audio_url: mp3Uri(f), language: 'en', task: 'transcribe', version: '3' }); return { text: (j.text || '').trim(), ms, usd: ms / 1000 * 0.001111111 }; } },
  'whisper-v3+prompt-fal': { label: 'Whisper large-v3 + prompt (fal whisper)', vocab: 'prompt', price: 0.36,
    run: async (f, terms) => { const { j, ms } = await fal('fal-ai/whisper', { audio_url: mp3Uri(f), language: 'en', task: 'transcribe', prompt: whisperPrompt(terms), chunk_level: 'segment' }); return { text: (j.text || '').trim(), ms, usd: null }; } },
  'voxtral-small': { label: 'Mistral Voxtral Small 24B + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('mistralai/voxtral-small-24b-2507', f, t, 'mp3') },
  'nemotron-omni': { label: 'NVIDIA Nemotron 3 Nano Omni + prompt (fal)', vocab: 'prompt', price: null,
    run: async (f, terms) => { const { j, ms } = await fal('nvidia/nemotron-3-nano-omni/audio', { audio_url: mp3Uri(f), prompt: PROMPT(terms), reasoning_mode: 'no_think', temperature: 0, max_tokens: 4096 }); return { text: (j.output || j.text || '').replace(/^<think>[\s\S]*?<\/think>/, '').trim(), ms, usd: null }; } },
  'qwen-omni': { label: 'Qwen3.8 Omni Flash + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('qwen/qwen3.8-omni-flash', f, t, 'mp3') },
  'gpt-audio-mini': { label: 'OpenAI gpt-audio-mini + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('openai/gpt-audio-mini', f, t, 'mp3') },
  'gemini-3.8-flash': { label: 'Gemini 3.8 Flash + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-3.8-flash', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'gemini-4-hydrogen': { label: 'Gemini 4 Hydrogen + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-4-hydrogen', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'gemini-4-carbon': { label: 'Gemini 4 Carbon + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-4-carbon', f, t, 'mp3', { reasoning: { effort: 'low' } }) },
  'gemini-4-neon': { label: 'Gemini 4 Neon + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-4-neon', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'gemini-4-argon': { label: 'Gemini 4 Argon + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-4-argon', f, t, 'mp3', { reasoning: { effort: 'low' } }) },
  'gemini-3.7-flash': { label: 'Gemini 3.7 Flash + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-3.7-flash', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'gemini-3.6-flash': { label: 'Gemini 3.6 Flash + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-3.6-flash', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'gemini-3.5-flash-lite': { label: 'Gemini 3.5 Flash-Lite + prompt (OpenRouter)', vocab: 'prompt', run: (f, t) => openrouter('google/gemini-3.5-flash-lite', f, t, 'mp3', { reasoning: { effort: 'minimal' } }) },
  'mai-transcribe-2+keyterms': { label: 'Microsoft MAI-Transcribe-2 + keyterms (OpenRouter STT)', vocab: 'keyterms', run: (f, t) => orstt('microsoft/mai-transcribe-2', f, { keyterms: t }) },
  'nemotron-3.5-transcribe+context': { label: 'NVIDIA Nemotron 3.5 Transcribe + context terms (OpenRouter STT)', vocab: 'prompt', run: (f, t) => orstt('nvidia/nemotron-3.5-transcribe', f, { prompt: `Transcribe with punctuation and capitalization. Context terms: ${t.join(', ')}.` }) },
  'qwen3-asr+context': { label: 'Qwen3-ASR-1.7B + context (OpenRouter STT)', vocab: 'prompt', run: (f, t) => orstt('qwen/qwen3-asr-1.7b', f, { prompt: t.join(', ') }) },
  'voxtral-mini-transcribe-3': { label: 'Mistral Voxtral Mini Transcribe 3 (OpenRouter STT)', vocab: 'keyterms', run: (f, t) => orstt('mistralai/voxtral-mini-transcribe-3-0', f, { keyterms: t }) },
  'cohere-transcribe-2': { label: 'Cohere Transcribe 2, 2B (open weights, local)', vocab: 'none', local: true, run: local },
  'cohere-transcribe-2-nano': { label: 'Cohere Transcribe 2 Nano, 450M (open weights, local)', vocab: 'none', local: true, run: local },
};
export { retry, openrouter };
