# Name bench

Which speech-to-text model spells the names you say? Every model gets the same audio and the same custom dictionary (as keyterms, contextual strings or a prompt, whatever it accepts), and we count the names it gets wrong.

## Leaderboard

| # | Engine | Dictionary | Names wrong | Dictation | Earnings | WER | Wait (p50) | $/hour |
|---|---|---|---|---|---|---|---|---|
| 1 | Gemini 4 Neon + prompt | prompt | 0.2% | 0.0% | 0.5% | 6.7% | 3.9 s | $2.09 |
| 2 | Gemini 4 Carbon + prompt | prompt | 0.2% | 0.0% | 0.5% | 6.8% | 4.7 s | $1.10 |
| 3 | Gemini 4 Argon + prompt | prompt | 0.4% | 0.0% | 1.1% | 6.5% | 3.0 s | $1.10 |
| 4 | Gemini 4 Hydrogen + prompt | prompt | 0.4% | 0.0% | 1.1% | 6.7% | 2.0 s | $0.92 |
| 5 | Qwen3.8 Omni Flash + prompt | prompt | 1.3% | 0.3% | 2.7% | 7.4% | 4.1 s | $0.07 |
| 6 | **ElevenLabs Scribe v2 + keyterms (Voice Use)** | keyterms | **1.7%** | 1.0% | 2.7% | 7.6% | 0.6 s | $0.25 |
| 7 | Gemini 3.6 Flash + prompt | prompt | 3.2% | 1.7% | 5.5% | 6.6% | 1.1 s | $0.19 |
| 8 | Mistral Voxtral Mini Transcribe 3 | keyterms | 4.1% | 2.1% | 7.1% | 8.0% | 0.7 s | $0.21 |
| 9 | ElevenLabs Scribe v3 + keyterms | keyterms | 6.0% | 0.7% | 14.3% | 12.3% | 0.4 s | $0.25 |
| 10 | Microsoft MAI-Transcribe-2 + keyterms | keyterms | 6.2% | 3.1% | 11.0% | 6.5% | 0.4 s | $0.11 |
| 11 | OpenAI gpt-audio-mini + prompt | prompt | 6.2% | 3.8% | 9.9% | 10.5% | 0.7 s | $0.12 |
| 12 | Gemini 3.7 Flash + prompt | prompt | 6.2% | 4.2% | 9.3% | 11.7% | 2.0 s | $0.19 |
| 13 | Mistral Voxtral Small 24B + prompt | prompt | 6.2% | 4.9% | 8.2% | 13.8% | 0.7 s | $0.37 |
| 14 | Gemini 3.8 Flash + prompt | prompt | 7.9% | 4.5% | 13.2% | 12.9% | 1.9 s | $0.19 |
| 15 | NVIDIA Nemotron 3 Nano Omni + prompt | prompt | 11.9% | 7.7% | 18.7% | 10.2% | 0.9 s | - |
| 16 | Gemini 3.5 Flash-Lite + prompt | prompt | 14.3% | 12.5% | 17.0% | 9.6% | 1.0 s | $0.09 |
| 17 | NVIDIA Nemotron 3.5 Transcribe + context terms | prompt | 15.4% | 13.2% | 18.7% | 11.2% | 0.4 s | $0.07 |
| 18 | Whisper large-v3 + prompt | prompt | 17.9% | 19.5% | 15.4% | 14.2% | 1.0 s | $0.36 |
| 19 | ElevenLabs Scribe v2, no keyterms | none | 23.9% | 23.3% | 24.7% | 10.8% | 0.4 s | $0.20 |
| 20 | ElevenLabs Scribe v3, no keyterms | none | 31.8% | 22.0% | 47.3% | 17.2% | 0.4 s | $0.20 |
| 21 | Apple Speech (on-device) + contextual strings | contextual strings | 33.9% | 21.6% | 53.3% | 21.4% | 0.6 s | free |
| 22 | Whisper large-v3 | none | 37.3% | 30.7% | 47.8% | 15.9% | 0.7 s | $0.36 |
| 23 | Qwen3-ASR-1.7B + context | prompt | 43.5% | 38.3% | 51.6% | 13.2% | 0.5 s | $0.03 |
| 24 | Apple SpeechTranscriber (on-device) | none | 58.4% | 50.9% | 70.3% | 19.3% | 0.1 s | free |
| 25 | Apple Speech (on-device) | none | 65.5% | 59.2% | 75.3% | 27.0% | 0.3 s | free |

Names wrong: share of dictionary names not spelled exactly, over 120 public clips (60 dictation + 60 earnings calls). Wait: one 8-13 s clip, one request at a time, upload included; Apple on-device on an M4. † provider errors on a few clips, scored on the rest.


**Name errors**: share of dictionary names in the reference that the model did not write with the exact spelling (case-insensitive, word-bounded). **WER**: word error rate, case and punctuation ignored. **p50 latency**: one request at a time on 12 dictation clips (8 to 13 s), upload included, from one server in the US; Apple runs on-device on an M4 MacBook. **$/hour**: list price per hour of audio, or OpenRouter's billed cost.

## Two tracks, 120 clips, all public

| Track | Audio | References | Names | Dictionary per clip |
|---|---|---|---|---|
| `dictation` | 60 dictation-style messages (8.5 min), 6 voices from 2 TTS engines: Kokoro (open weights) and MiniMax Speech 02 HD. No ElevenLabs voices, so Scribe gets no home advantage. | the script | 287 people, company, product and place names, most of them rare | the same 185-term dictionary for every clip |
| `earnings` | 60 clips of real earnings-call speech (15 s each, 45 calls, many accents, phone audio) from [Contextual Earnings-22](https://huggingface.co/datasets/argmaxinc/contextual-earnings22) | human | the clip's entity list | the call's keyword list, with distractors |

The earnings audio is downloaded from Hugging Face by `src/fetch-earnings.py`; it is not copied into this repo.

**Does a public set predict real use?** We also ran every model on 60 private voice notes from one of us (47 min, 92 names, his own dictionary). Those clips stay private. The public dictation track ranks the 21 shared models the same way (Spearman 0.92); the error rates are lower because TTS audio is cleaner than a real mic.

## Reproduce

```sh
cd bench
cp .env.example .env                 # ELEVENLABS_API_KEY, OPENROUTER_API_KEY, FAL_KEY
npm run fetch                        # earnings audio from Hugging Face (needs uv)
npm run bench                        # every API model, both tracks, then the latency pass
npm run score                        # writes results/leaderboard.md
```

One model: `node --env-file=.env src/run.mjs dictation scribe-v2+keyterms`. A full run costs about $2 in API calls. Runs are resumable; delete `results/raw/<track>/<model>` to redo one.

Apple (macOS 26+, on-device, free):

```sh
swiftc -O -swift-version 5 apple/main.swift -o apple-stt
./apple-stt --audio data/dictation/audio --out results/raw/dictation --model apple-speech+vocab --engine dictation --vocab data/dictation/vocab.json
./apple-stt --audio data/earnings/audio --out results/raw/earnings --model apple-speech+vocab --engine dictation --clips data/earnings/clips.jsonl
```


New audio: `node --env-file=.env src/gen-tts.mjs` rebuilds the dictation track from `data/dictation/clips.jsonl` (needs `FAL_KEY`).

## Caveats

- 60 + 60 clips. Differences of a point or two are noise; use `results/leaderboard.json` for per-track counts.
- Scribe v3 returned only part of the audio on several multi-speaker earnings clips (it kept the main speaker); Scribe v2 did not. For one person dictating, that is harmless.
- Gemini 3.8 Flash refused 7 clips and Gemini 3.7 Flash 6 on safety grounds; they count as empty transcripts.
- Gemini 4 Argon was one of two listeners used to settle disputed words in the private references, so its private score may lean its way. The public references do not have that problem.
- LLM-style audio models (Gemini, Qwen Omni, gpt-audio, Voxtral Small, Nemotron Omni) can answer or summarize instead of transcribing. They get the same prompt, in `src/providers.mjs`.
- Prices change. Checked Dec 7, 2026.
