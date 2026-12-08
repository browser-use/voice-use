| # | Model | Dictionary | Name errors | Names: dictation | Names: earnings | WER | p50 latency | $/hour |
|---|---|---|---|---|---|---|---|---|
| 1 | Gemini 4 Neon + prompt (OpenRouter) | prompt | **0.2%** | 0.0% | 0.5% | 6.7% | 3.91 s | $2.09 |
| 2 | Gemini 4 Carbon + prompt (OpenRouter) | prompt | **0.2%** | 0.0% | 0.5% | 6.8% | 4.67 s | $1.10 |
| 3 | Gemini 4 Argon + prompt (OpenRouter) | prompt | **0.4%** | 0.0% | 1.1% | 6.5% | 2.99 s | $1.10 |
| 4 | Gemini 4 Hydrogen + prompt (OpenRouter) | prompt | **0.4%** | 0.0% | 1.1% | 6.7% | 2.00 s | $0.92 |
| 5 | Qwen3.8 Omni Flash + prompt (OpenRouter) | prompt | **1.3%** | 0.3% | 2.7% | 7.4% | 4.06 s | $0.07 |
| 6 | ElevenLabs Scribe v2 + keyterms | keyterms | **1.7%** | 1.0% | 2.7% | 7.6% | 0.59 s | $0.25 |
| 7 | Gemini 3.6 Flash + prompt (OpenRouter) | prompt | **3.2%** | 1.7% | 5.5% | 6.6% | 1.15 s | $0.19 |
| 8 | Mistral Voxtral Mini Transcribe 3 (OpenRouter STT) | keyterms | **4.1%** | 2.1% | 7.1% | 8.0% | 0.66 s | $0.21 |
| 9 | ElevenLabs Scribe v3 + keyterms | keyterms | **6.0%** | 0.7% | 14.3% | 12.3% | 0.42 s | $0.25 |
| 10 | Microsoft MAI-Transcribe-2 + keyterms (OpenRouter STT) | keyterms | **6.2%** | 3.1% | 11.0% | 6.5% | 0.41 s | $0.11 |
| 11 | OpenAI gpt-audio-mini + prompt (OpenRouter) | prompt | **6.2%** | 3.8% | 9.9% | 10.5% | 0.72 s | $0.12 |
| 12 | Gemini 3.7 Flash + prompt (OpenRouter) | prompt | **6.2%** | 4.2% | 9.3% | 11.7% | 2.00 s | $0.19 |
| 13 | Mistral Voxtral Small 24B + prompt (OpenRouter) | prompt | **6.2%** | 4.9% | 8.2% | 13.8% | 0.70 s | $0.37 |
| 14 | Gemini 3.8 Flash + prompt (OpenRouter) | prompt | **7.9%** | 4.5% | 13.2% | 12.9% | 1.85 s | $0.19 |
| 15 | NVIDIA Nemotron 3 Nano Omni + prompt (fal) | prompt | **11.9%** | 7.7% | 18.7% | 10.2% | 0.90 s | - |
| 16 | Gemini 3.5 Flash-Lite + prompt (OpenRouter) | prompt | **14.3%** | 12.5% | 17.0% | 9.6% | 1.02 s | $0.09 |
| 17 | NVIDIA Nemotron 3.5 Transcribe + context terms (OpenRouter STT) | prompt | **15.4%** | 13.2% | 18.7% | 11.2% | 0.44 s | $0.07 |
| 18 | Whisper large-v3 + prompt (fal whisper) | prompt | **17.9%** | 19.5% | 15.4% | 14.2% | 1.01 s | $0.36 |
| 19 | ElevenLabs Scribe v2, no keyterms | none | **23.9%** | 23.3% | 24.7% | 10.8% | 0.45 s | $0.20 |
| 20 | ElevenLabs Scribe v3, no keyterms | none | **31.8%** | 22.0% | 47.3% | 17.2% | 0.41 s | $0.20 |
| 21 | Apple Speech (on-device, SpeechAnalyzer DictationTranscriber) + contextual strings | contextual strings | **33.9%** | 21.6% | 53.3% | 21.4% | 0.56 s | free |
| 22 | Whisper large-v3 (fal wizper) | none | **37.3%** | 30.7% | 47.8% | 15.9% | 0.71 s | $0.36 |
| 23 | Qwen3-ASR-1.7B + context (OpenRouter STT) | prompt | **43.5%** | 38.3% | 51.6% | 13.2% | 0.46 s | $0.03 |
| 24 | Apple SpeechTranscriber (on-device, SpeechAnalyzer; ignores contextual strings) | none | **58.4%** | 50.9% | 70.3% | 19.3% | 0.15 s | free |
| 25 | Apple Speech (on-device, SpeechAnalyzer DictationTranscriber) | none | **65.5%** | 59.2% | 75.3% | 27.0% | 0.34 s | free |

\* latency measured with all models running at once, not comparable. API models: one call at a time, 12 dictation clips. Apple: on-device, M4.
