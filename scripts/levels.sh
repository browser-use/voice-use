#!/bin/bash
# A clip's mic levels, one per line at 30 Hz, normalized like the app's meter: RMS in dBFS -> (dB + 50) / 50,
# clamped 0...1. Feeds `VoiceUse --demo DIR --levels levels.txt`.
#   scripts/levels.sh CLIP.m4a > /tmp/levels.txt
# Local only: never commit audio or levels derived from it.
set -euo pipefail
clip=${1:?usage: scripts/levels.sh CLIP.m4a > levels.txt}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
afconvert -f WAVE -d LEI16@48000 -c 1 "$clip" "$tmp/clip.wav"
python3 -I - "$tmp/clip.wav" <<'PY'
import array, math, struct, sys
data = open(sys.argv[1], "rb").read()
# afconvert writes WAVE_FORMAT_EXTENSIBLE, which the wave module rejects: find the data chunk by hand.
i = 12
while data[i:i + 4] != b"data":
    i += 8 + struct.unpack("<I", data[i + 4:i + 8])[0]
size = struct.unpack("<I", data[i + 4:i + 8])[0]
samples = array.array("h", data[i + 8:i + 8 + size - size % 2])
hop = 48000 // 30
for i in range(0, len(samples) - hop + 1, hop):
    rms = math.sqrt(sum(s * s for s in samples[i:i + hop]) / hop) / 32768
    db = 20 * math.log10(rms) if rms > 0 else -160
    print(f"{min(1, max(0, (db + 50) / 50)):.3f}")
PY
