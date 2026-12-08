#!/bin/sh
# Carries your Wispr Flow dictionary over to Voice Use: reads Wispr's database read-only (immutable, never locks or
# writes it) and writes ~/.config/voice-use/vocabulary.json in the vocab/vocabulary.mjs format, scored like it
# (manual entry 30, else 10, plus uses up to 40). vocab/build.mjs does this and more; this needs only sqlite3 and python3.
# Usage: import-wispr.sh [--force]   (refuses to overwrite an existing vocabulary.json without --force)
set -e
db="$HOME/Library/Application Support/Wispr Flow/flow.sqlite"
out="$HOME/.config/voice-use/vocabulary.json"
[ -r "$db" ] || { echo "no Wispr Flow database at $db"; exit 1; }
if [ -s "$out" ] && [ "$1" != "--force" ]; then echo "$out exists; --force to replace it"; exit 1; fi
command -v sqlite3 >/dev/null || { echo "sqlite3 missing"; exit 1; }
mkdir -p "$(dirname "$out")"; chmod 700 "$(dirname "$out")"
tmp=$(mktemp)
sqlite3 -readonly -json "file:$db?immutable=1" \
  "SELECT COALESCE(NULLIF(replacement,''), phrase) AS term, (CASE WHEN manualEntry THEN 30 ELSE 10 END) + MIN(COALESCE(frequencyUsed,0), 40) AS weight, COALESCE(lastUsed, modifiedAt) AS lastSeen FROM Dictionary WHERE isDeleted = 0 AND isSnippet = 0 ORDER BY weight DESC" > "$tmp" 2>/dev/null || echo "[]" > "$tmp"
python3 - "$tmp" "$out" <<'PY'
import json, re, sys, unicodedata
rows = json.load(open(sys.argv[1])) if open(sys.argv[1]).read(1) else []
def normalize(raw):
    # vocabulary.mjs normalizeTerm: 2-49 chars, <= 5 words, a letter, nothing Scribe rejects, no email/URL/path.
    if not isinstance(raw, str) or len(raw) > 200 or re.search(r"[@/\\:<>{}\[\]]|\bhttps?\b", raw): return None
    t = unicodedata.normalize("NFKC", raw)
    t = re.sub(r"[^\w .'&+_-]+", " ", t, flags=re.UNICODE)
    t = re.sub(r"\s+", " ", t).strip()
    t = re.sub(r"^[-.'&+_ ]+|[-.'&+_ ]+$", "", t)
    if len(t) < 2 or len(t) >= 50 or not re.search(r"[^\W\d_]", t) or len(t.split(" ")) > 5: return None
    return t
seen, entries = set(), []
for r in rows:
    t = normalize(r.get("term"))
    if not t or t.lower() in seen: continue
    seen.add(t.lower())
    entries.append({"term": t, "weight": r.get("weight") or 10, "sources": ["wispr-dictionary"], "lastSeen": r.get("lastSeen"), "pinned": False})
json.dump({"version": 1, "minedAt": None, "entries": entries[:2000], "blocked": []}, open(sys.argv[2], "w"), indent=1, ensure_ascii=False)
print(f"{len(entries)} terms -> {sys.argv[2]}")
PY
chmod 600 "$out"; rm -f "$tmp"
