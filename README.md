<img src="docs/banner.svg" alt="Voice Use" width="100%" />

# Voice Use

Mac dictation that spells names right. Press Fn+Space, talk, and the text lands at your cursor, with your teammates', customers' and tools' names spelled the way you spell them.

<p align="center"><img src="docs/dictating.gif" alt="The Voice Use pill while you dictate: it listens, latches, transcribes, and checks off when the text lands" width="464" /></p>

```
  ● Fn+Space                          a small pill shows your voice level
  │
  ● you talk
  │
  ● Fn+Space again  ──▶  ElevenLabs Scribe
  │                      + your dictionary as keyterms
  ✓ pasted at your cursor             "call Wojciech about the Hetzner invoice"
```


## Why

Every dictation app gets the normal words right. The names are what you fix by hand. We ran 25 speech engine setups on the same clips, each with the same custom dictionary, and counted the names they got wrong.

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


Full table, method and the one command to rerun it: [`bench/`](bench/README.md).

## Install

1. Download `VoiceUse-<version>.zip` from [Releases](../../releases), unzip, drag **Voice Use.app** to Applications.
2. Get an ElevenLabs API key (speech-to-text costs about $0.25 per hour of talking) and save it:
   ```sh
   mkdir -p ~/.config/voice-use && printf '{"apiKey": "%s"}\n' "YOUR_KEY" > ~/.config/voice-use/config.json && chmod 600 ~/.config/voice-use/config.json
   ```
3. Open Voice Use, allow **Microphone**, and turn Voice Use on under **System Settings → Privacy & Security → Accessibility** (that's how it sees Fn and pastes for you).

> **0.3.0 is signed but not notarized yet.** macOS will block the first launch: open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to Voice Use. A notarized build replaces it before the public release.

From source: `scripts/build.sh && open "dist/Voice Use.app"` (Xcode 15+, macOS 14+).

## Use it

| Keys | What |
| --- | --- |
| **Fn+Space** | start talking hands-free, **Fn+Space** again pastes |
| hold **Fn** | push to talk, release pastes |
| **X** on the pill | cancel, nothing is pasted |
| **Option+V** | paste the latest transcript again |
| **Ctrl+Opt+Space** | search everything you ever dictated, Return pastes |

The menu bar icon has the rest: **Microphone**, **Play last recording** (hear what Scribe heard next to what it wrote), and **History** with every transcript and its audio, kept on your Mac.

## Your dictionary

One JSON file, `~/.config/voice-use/vocabulary.json`: `["Wojciech", "Supabase", "Hetzner"]`, or `{"entries": [{"term": "Tinybird", "weight": 9, "pinned": false}]}`. Each dictation sends the best-ranked terms as Scribe keyterms, plus the name and window title of the app you're dictating into (so they go to ElevenLabs too).

`node vocab/build.mjs` builds it for you from the names you already use: your Wispr Flow dictionary and history, and your Claude Code and Codex prompts from the last 90 days, all read locally.

### Carbon re-check (optional, off by default)

For long dictations you can have a second model fix the names Scribe missed. Scribe's text still pastes at once; then, for clips of 30 s or more, Gemini 4 Carbon (through OpenRouter) hears the same clip with your whole dictionary and Scribe's draft, and changes only misheard names. The fix replaces the draft in History, on the clipboard (if the draft is still there) and in the text field you dictated into (only when the draft is still in it, exactly once). If anything fails, or the answer looks like a rewrite rather than a name fix, Scribe's text stays.

Turn it on in `~/.config/voice-use/config.json`:

```json
{"carbonRecheck": true, "openrouterKey": "sk-or-..."}
```

`OPENROUTER_API_KEY` works instead of `openrouterKey`; only OpenRouter keys (`sk-or-`) are accepted. `"carbonMinSeconds": 30` sets the cutoff. Each re-check logs a timing line (never text or audio) to `~/Library/Logs/Voice Use/carbon.jsonl`. With it on, those clips also go to OpenRouter and Google.

## Privacy

Your audio goes from your Mac straight to ElevenLabs with your key. No server of ours sits in between, and there is no telemetry. ElevenLabs keeps API audio and may use it to improve their models unless you opt out under **Data use** in your ElevenLabs account; zero retention is only offered on their enterprise plan. Transcripts and recordings stay on your Mac in `~/Library/Application Support/Voice Use`.

## License

MIT. The benchmark data has its own notices in [`bench/data`](bench/data).
