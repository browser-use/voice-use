// The voice dictionary: names and jargon Scribe should spell right, owned by this Mac.
// <dir>/vocabulary.json holds terms only, never sentences:
//   {version, minedAt, entries: [{term, weight, sources, lastSeen, pinned, mined, boost}], blocked}
// weight = mined + boost. `mined` is recomputed by each mining run, `boost` is what the user
// taught it: +LEARN per correction made to a transcript, -DEMOTE per dictionary term deleted
// from one. A term whose weight falls to 0 is dropped and blocked; add/learn unblocks.
// Mining (mine(), `node vocab/vocabulary.mjs seed`) reads, on this Mac only: Wispr Flow's
// dictionary and history (read-only, immutable: never locks or writes its database), and the
// messages the user typed or dictated to Claude Code and Codex. Only terms leave it, and only to
// Scribe as keyterms.
import fs from "node:fs";
import fsp from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { fork } from "node:child_process";
import { fileURLToPath } from "node:url";
import { gunzipSync } from "node:zlib";

export const VOCAB = {
  entries: 2000,
  view: 200,
  learn: 25,
  demote: 5,
  manual: 50,
  // Mining: files touched in the last `days`; an occurrence `halfLife` days old counts half.
  days: 90,
  halfLife: 30,
  // A mined word needs this many uses in at least `messages` different messages.
  uses: 3,
  messages: 2,
  // A background re-miner may re-mine when older than this: about twice a week.
  stale: 3.5 * 24 * 3600_000,
};
const MINED_SOURCES = new Set(["wispr-dictionary", "wispr-history", "claude", "codex", "repo"]);
const fail = (message, status) => Object.assign(new Error(message), { status });

// Chat words, contractions without the apostrophe, and names Scribe already spells right.
const STOP = new Set(
  `ok okay oki yeah yea yep yup nope nah hmm hm uh um uhm ah oh ooh wow lol lmao rofl haha hahaha hehe omg wtf btw tbh imo imho idk
  pls plz thx ty np wdym youn gonna wanna gotta kinda sorta dunno lemme gimme dont doesnt didnt cant wont isnt arent wasnt werent shouldnt
  wouldnt couldnt havent hasnt hadnt im ive id youre youve theyre theyve thats whats wheres theres heres lets ill itll hes shes
  weve were ya yo hey hi hello bye etc eg ie vs via aka asap fyi rn ngl afaik iirc todo todos fuck fucking fucked shit shitty damn
  crap bullshit ass dude bro guys jan feb mar apr jun jul aug sep sept oct nov dec mon tue tues wed thu thurs fri sat sun
  ms px pt em gb mb kb tb usd eur utc pst pdt est cet min mins max sec secs avg pid sth smth esc ids idx cmd ctrl alt tsc env
  vars var args arg params param str int bool enum impl fn func init stdout stderr stdin pr prs fix fixes app apps api apis ui ux url urls repo repos bug bugs login signup email emails
  online offline website websites laptop laptops iphone ipad mac macbook macos ios android linux windows google youtube twitter
  github gmail chrome safari apple microsoft amazon python javascript typescript json html css sql http https www com org io dev
  md mjs js ts rs py sh txt png jpg pdf csv yaml yml toml env env config configs dir dirs src lib tmp img doc docs info ai llm llms
  gpu cpu ram ssd usb wifi ok'd i'm i've i'd i'll it's that's don't can't won't didn't doesn't isn't there's let's`
    .split(/\s+/)
    .filter(Boolean),
);
const MODERN = new Set(
  `internet podcast smartphone selfie blog blogs online username password passwords browser browsers download downloads upload
  uploads update updates refactor refactoring workflow workflows dashboard dashboards backend frontend fullstack startup startups
  timestamp timestamps codebase codebases checkbox dropdown popup popups screenshot screenshots plugin plugins endpoint endpoints
  webhook webhooks async sync debug debugging deploy deployed deploying deployment deployments rollout rollback rollbacks
  hackathon onboarding offboarding feedback signup signups devops metadata dataset datasets benchmark benchmarks inbox emoji
  emojis wifi setup setups cleanup timeout timeouts admin admins infra rerun reruns lookup lookups fallback fallbacks anymore
  stats analyse analyze demo demos bot bots workspace workspaces inline sidebar timeline timelines runtime runtimes spec specs
  localhost latency schema schemas outage outages ping pings sandbox sandboxes diff diffs git telemetry captcha captchas
  headless waitlist uncached unverified undelivered allowlist blocklist cron crons readme npm grep svg latex cyan thingy
  blah shitload posted repost toolbar navbar homepage hostname username usernames changelog walkthrough tooltip tooltips
  autocomplete subfolder subfolders keyboard shortcut shortcuts const refs temp stat stats regex callback callbacks
  placeholder placeholders backup backups clickable reachable redacted intro blocker blockers breakage incl january february
  march april june july august september october november december`
    .split(/\s+/)
    .filter(Boolean),
);

// Common English: english-words.txt.gz (SCOWL 35, ~39k words with their inflections; its
// header has the copyright), plus MODERN, plus the inflections isCommon() strips.
let english;
export function englishWords(file = fileURLToPath(new URL("./english-words.txt.gz", import.meta.url))) {
  if (english) return english;
  english = new Set(MODERN);
  for (const word of gunzipSync(fs.readFileSync(file)).toString("utf8").split("\n")) if (/^[a-z]+$/.test(word)) english.add(word);
  return english;
}
export function isCommon(word, words = englishWords()) {
  // you're, couldn't, we'll: the part before the apostrophe decides.
  const lower = word.toLowerCase().replace(/’/g, "'");
  if (STOP.has(lower)) return true;
  const w = lower.replace(/'s$/, "").replace(/n't$/, "").replace(/'(re|ll|ve|d|m)$/, "");
  if (/^(a?h+a+)+h*$|^(he)+h?$|^l+m+f*a+o+$/.test(w)) return true;
  if (words.has(w) || STOP.has(w)) return true;
  const stems = [];
  if (w.endsWith("ies")) stems.push(w.slice(0, -3) + "y");
  if (w.endsWith("es")) stems.push(w.slice(0, -2));
  if (w.endsWith("s")) stems.push(w.slice(0, -1));
  if (w.endsWith("ied")) stems.push(w.slice(0, -3) + "y");
  if (w.endsWith("ed")) stems.push(w.slice(0, -2), w.slice(0, -1));
  if (w.endsWith("ing")) stems.push(w.slice(0, -3), w.slice(0, -3) + "e");
  if (w.endsWith("ly")) stems.push(w.slice(0, -2));
  if (w.endsWith("er")) stems.push(w.slice(0, -2), w.slice(0, -1));
  if (w.endsWith("est")) stems.push(w.slice(0, -3));
  // running -> runn -> run, stopped -> stopp -> stop
  for (const s of [...stems]) if (/(.)\1$/.test(s)) stems.push(s.slice(0, -1));
  if (stems.some((s) => s.length > 2 && (words.has(s) || STOP.has(s)))) return true;
  // A typo of a word: two neighbouring letters swapped (liek, wiht, prbolems).
  if (/^[a-z]{4,}$/.test(w))
    for (let i = 0; i + 1 < w.length; i++) if (w[i] !== w[i + 1] && words.has(w.slice(0, i) + w[i + 1] + w[i] + w.slice(i + 2))) return true;
  return false;
}

// One term as Scribe takes it, or null: 2-49 characters, at most 5 words, a letter in it,
// nothing Scribe rejects (< > { } [ ] \), and no email, URL, path or sentence.
export function normalizeTerm(raw) {
  if (typeof raw !== "string" || raw.length > 200 || /[@/\\:<>{}[\]]|\bhttps?\b/.test(raw)) return null;
  const term = raw
    .normalize("NFKC")
    .replace(/[^\p{L}\p{N} .'&+_-]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^[-.'&+_ ]+|[-.'&+_ ]+$/g, "");
  if (term.length < 2 || term.length >= 50 || !/\p{L}/u.test(term) || term.split(" ").length > 5) return null;
  return term;
}

// ---- Mining ----

const WORD = /[\p{L}\p{N}][\p{L}\p{N}'’._-]*[\p{L}\p{N}]|\p{L}/gu;
// Capitalized anyway, and Scribe spells them: not names.
const CALENDAR = new Set("january february march april may june july august september october november december monday tuesday wednesday thursday friday saturday sunday".split(" "));
// Never the first or last word of a name (More History The -> More History).
const FUNCTION = new Set("the a an and or of to in on at for by with from is are was it this that my your our we you i not no so but if as".split(" "));
// An id, not a word: UUIDs, commit hashes, hex colours (a4f806aa-…, build-c16bd2e, C9C9CD), long
// numbers (case-5382, wsgp2022), mixed ids (C0B52LVE5L1), handles and counters (seanamm8,
// budget2). H100, p95, k8s, gpt-6-luna and v4 stay.
function idLike(token, words) {
  const parts = token.split(/[-_]/).filter(Boolean);
  if (parts.some((p) => /^[\p{N}a-f]{6,}$/iu.test(p) && /\p{N}/u.test(p))) return true;
  if (/\p{N}{4}/u.test(token) || (/\p{N}{3}/u.test(token) && token.length > 5)) return true;
  if ((token.match(/(?=\p{L}\p{N}|\p{N}\p{L})/gu) ?? []).length >= 3) return true;
  return parts.some((p) => {
    const m = p.match(/^(\p{L}{4,})\p{N}+$/u);
    return !!m && (/^\p{Ll}{6,}$/u.test(m[1]) || (!/^\p{Lu}+$/u.test(m[1]) && isCommon(m[1], words)));
  });
}
const DOTTED = /^\p{L}[\p{L}\p{N}-]*\.(js|ai|io|dev|so|sh|app|com)$/iu;
// Code, links, paths, emails and system tags out; what's left is what the user said.
function prose(text) {
  return text
    .replace(/\\[nt]/g, "\n")
    .replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, " ")
    .replace(/```[\s\S]*?(```|$)/g, "\n")
    .replace(/\bhttps?:\/\/\S+/g, " ")
    .replace(/\S+@\S+\.\S+/g, " ")
    .replace(/(^|\s)[~.]?\/\S*/g, " ")
    .replace(/\S+\/\S+/g, " ")
    .replace(/[`*_#>|]/g, " ");
}

// What one message says about each candidate term. `known`: lowercase repo names, which make
// a kebab name of plain words (browser-harness) count.
export function candidates(text, { words = englishWords(), known = new Set() } = {}) {
  const found = [];
  const sentences = prose(text).split(/(?<=[.!?])\s+|\n+/);
  let total = 0, plain = 0;
  for (const sentence of sentences) {
    const tokens = [...sentence.matchAll(WORD)].map((m) => m[0].replace(/['’]s$/, ""));
    let run = [];
    const flush = () => {
      while (run.length && FUNCTION.has(run[0].word.toLowerCase())) run.shift();
      while (run.length && FUNCTION.has(run.at(-1).word.toLowerCase())) run.pop();
      // Plain words with some shouted (VERDICT NOT YET, Verdict NOT YET) are emphasis, not a name.
      const shout = run.every((t) => isCommon(t.word, words)) && run.some((t) => /^\p{Lu}{2,}$/u.test(t.word));
      if (run.length >= 2 && run.length <= 3 && !shout) found.push({ term: run.map((t) => t.word).join(" "), cap: true, phrase: true });
      run = [];
    };
    tokens.forEach((token, i) => {
      total++;
      const lower = token.toLowerCase();
      const common = isCommon(token, words);
      if (common && /^\p{Ll}/u.test(token)) plain++;
      const capital = /^\p{Lu}/u.test(token);
      // Capitalized words in a row mid-sentence (Browser Use, Wispr Flow), none a stop word.
      if (capital && !STOP.has(lower) && token.length > 1 && (i > 0 || run.length)) run.push({ word: token });
      else if (capital && i === 0 && !common && !STOP.has(lower)) run.push({ word: token });
      else flush();
      if (token.length < 2 || token.length > 40 || STOP.has(lower)) return;
      if (/^\p{N}/u.test(token) || idLike(token, words)) return;
      if (token.includes(".") && !DOTTED.test(token)) return;
      if (DOTTED.test(token) && /\.(js|ts|mjs|rs|py|sh|md)$/i.test(token) && !/^\p{Lu}/u.test(token)) return;
      const camel = /\p{Ll}\p{Lu}|^\p{Lu}{2,}\p{Ll}/u.test(token);
      // A dictionary word only ever counts as a name (capitalized mid-sentence), never as an
      // acronym, CamelCase or version: ALL, aLL and Gets are still "all" and "gets".
      if (common) {
        if (i > 0 && !/^\p{Lu}+$/u.test(token) && !CALENDAR.has(lower)) found.push({ term: token, proper: true, cap: capital });
        return;
      }
      // camelCase identifiers (idleReason) are code, not speech; iPhone and reCAPTCHA stay.
      if (/^\p{Ll}{3,}\p{Lu}/u.test(token)) return;
      // Short lowercase non-words are typos (cna, th): v4 and o3 stay.
      if (token.length <= 3 && /^\p{Ll}+$/u.test(token)) return;
      const acronym = /^\p{Lu}{2,6}\d*s?$/u.test(token) && !common;
      const digits = /\p{N}/u.test(token) && token.length <= 12;
      const joined = /[-_]/.test(token);
      const parts = token.split(/[-_]/).filter(Boolean);
      if (camel || acronym || digits) found.push({ term: token });
      else if (joined) {
        if (parts.some((p) => !isCommon(p, words) && /\p{L}{2}/u.test(p)) || known.has(lower)) found.push({ term: token, repo: known.has(lower) });
      } else found.push({ term: token });
    });
    flush();
  }
  // Not English (another language, code, a log): nothing from it.
  if (total >= 6 && plain / total < 0.35) return [];
  return found;
}

// Counts from many messages -> ranked terms. Each use scores 0.5^(age/halfLife).
export class Tally {
  constructor({ now = Date.now(), halfLife = VOCAB.halfLife, words = englishWords(), known = new Set() } = {}) {
    Object.assign(this, { now, halfLife, words, known });
    this.terms = new Map();
    this.messages = 0;
    this.bySource = {};
    this.texts = new Set();
    this.perSession = 3;
  }
  // `session`: one chat; a term counts at most `perSession` times from it, so one scripted loop
  // can't fill the dictionary. The same text twice (a resend, a template) counts once.
  add(text, time, source, session = source) {
    if (typeof text !== "string" || !text.trim() || text.length > 8000) return;
    const digest = text.trim().slice(0, 400) + "|" + text.length;
    if (this.texts.has(digest)) return;
    this.texts.add(digest);
    const at = Number.isFinite(time) ? Math.min(time, this.now) : this.now;
    const decay = 0.5 ** ((this.now - at) / 86400_000 / this.halfLife);
    const message = ++this.messages;
    this.bySource[source] = (this.bySource[source] ?? 0) + 1;
    for (const c of candidates(text, { words: this.words, known: this.known })) {
      const key = c.term.toLowerCase();
      let t = this.terms.get(key);
      if (!t) this.terms.set(key, (t = { forms: new Map(), uses: 0, score: 0, caps: 0, seen: new Set(), sessions: new Map(), last: 0, sources: new Set(), proper: true, repo: false }));
      const fromSession = t.sessions.get(session) ?? 0;
      if (fromSession >= this.perSession) continue;
      t.sessions.set(session, fromSession + 1);
      t.forms.set(c.term, (t.forms.get(c.term) ?? 0) + 1);
      t.uses++;
      t.score += decay;
      if (c.cap) t.caps++;
      if (!c.proper) t.proper = false;
      if (c.repo) t.repo = true;
      t.seen.add(message);
      t.last = Math.max(t.last, at);
      t.sources.add(source);
    }
  }
  ranked({ uses = VOCAB.uses, messages = VOCAB.messages } = {}) {
    // A plural counts for its singular when both were said (subagents -> subagent, IPs -> IP):
    // one keyterm covers both, and the slot goes to another name. Not dictionary words (to/TOS),
    // -ss words (harness is no plural of a typo "harnes") or a capital S (TLS).
    const terms = new Map([...this.terms].map(([k, t]) => [k, { ...t, seen: new Set(t.seen), sources: new Set(t.sources) }]));
    for (const [key, t] of [...terms]) {
      const singular = [key.slice(0, -1), key.slice(0, -2)].find((k, n) => key.endsWith(n ? "es" : "s") && k.length > 1 && terms.has(k));
      if (!singular || !terms.has(key) || key.endsWith("ss")) continue;
      const s = terms.get(singular);
      // A lowercase s, as said: TLS and AWS are names, not plurals of TL and AW.
      if (s.proper || t.proper || ![...t.forms.keys()].every((f) => f.endsWith("s"))) continue;
      s.uses += t.uses;
      s.score += t.score;
      s.caps += t.caps;
      for (const m of t.seen) s.seen.add(m);
      for (const src of t.sources) s.sources.add(src);
      s.last = Math.max(s.last, t.last);
      s.proper &&= t.proper;
      s.repo ||= t.repo;
      terms.delete(key);
    }
    const out = [];
    for (const t of terms.values()) {
      if (t.uses < uses || t.seen.size < messages) continue;
      // A dictionary word is a name only when it's capitalized most times it's used mid-sentence.
      if (t.proper && t.caps / t.uses < 0.7) continue;
      // Its most used spelling, but a capitalized one used a quarter of the time wins (codex -> Codex).
      const forms = [...t.forms].sort((a, b) => b[1] - a[1]);
      const capital = !/\p{N}/u.test(forms[0][0]) && forms.find(([form, n]) => /\p{Lu}/u.test(form) && n >= t.uses / 4);
      const term = normalizeTerm((capital || forms[0])[0]);
      if (!term) continue;
      const sources = [...t.sources];
      if (t.repo) sources.push("repo");
      out.push({ term, score: t.score, uses: t.uses, lastSeen: new Date(t.last).toISOString(), sources });
    }
    // A phrase that's only ever its words' company (each word already a term) adds nothing.
    return out.sort((a, b) => b.score - a.score);
  }
}

// Wispr Flow's database, opened immutable: no lock, no -shm, no write, ever. A write still in
// its WAL is missed until Wispr checkpoints it.
async function openWispr(file) {
  try {
    await fsp.access(file, fs.constants.R_OK);
  } catch {
    return null;
  }
  const { DatabaseSync } = await import("node:sqlite");
  const url = new URL("file:");
  url.pathname = file;
  url.searchParams.set("mode", "ro");
  url.searchParams.set("immutable", "1");
  return new DatabaseSync(url, { readOnly: true });
}
const sqliteTime = (s) => (typeof s === "string" ? Date.parse(s.replace(" ", "T").replace(" +00:00", "Z")) : NaN);

// The words the user asked Wispr to spell their way: what it writes (replacement) or the phrase itself.
export function wisprDictionary(db, words = englishWords()) {
  const out = [];
  for (const row of db.prepare("SELECT phrase, replacement, frequencyUsed, manualEntry, lastUsed, modifiedAt FROM Dictionary WHERE isDeleted = 0 AND isSnippet = 0").all()) {
    const term = normalizeTerm(row.replacement || row.phrase);
    if (!term || term.split(" ").every((w) => isCommon(w, words) && /^\p{Ll}/u.test(w))) continue;
    const at = sqliteTime(row.lastUsed) || sqliteTime(row.modifiedAt) || Date.now();
    out.push({ term, score: (row.manualEntry ? 30 : 10) + Math.min(Number(row.frequencyUsed) || 0, 40), lastSeen: new Date(at).toISOString(), sources: ["wispr-dictionary"] });
  }
  return out;
}
export function wisprHistory(db, tally, since) {
  const rows = db.prepare("SELECT COALESCE(editedText, formattedText, asrText) AS text, timestamp FROM History WHERE timestamp >= ? AND isArchived = 0").iterate(new Date(since).toISOString().replace("T", " ").replace("Z", " +00:00"));
  // Each dictation its own session: there's no chat to group them by.
  for (const row of rows) tally.add(row.text, sqliteTime(row.timestamp), "wispr-history", row.timestamp);
}

// Lines of a JSONL file, only those that might be a user message (cheap test before JSON.parse).
async function* userLines(file, marker) {
  const lines = readline.createInterface({ input: fs.createReadStream(file, { encoding: "utf8", highWaterMark: 1 << 20 }), crlfDelay: Infinity });
  for await (const line of lines) {
    if (line.length > 64_000) continue;
    const head = line.slice(0, 600);
    if (head.includes(marker) && !head.includes('"tool_result"')) yield line;
  }
}
const textOf = (content) =>
  typeof content === "string" ? content : Array.isArray(content) ? content.filter((c) => ["text", "input_text"].includes(c?.type)).map((c) => c.text).join("\n") : "";
// A human message, not a tool result, slash command, hook, injected context or script.
const said = (text) => !!text && !/^\s*(<|\[Request interrupted|Caveat:|# AGENTS\.md|# Context from my IDE|This session is being continued)/.test(text);

export async function claudeMessages(root, tally, since) {
  let dirs = [];
  try {
    dirs = await fsp.readdir(root, { withFileTypes: true });
  } catch {
    return;
  }
  for (const dir of dirs) {
    // Agents run by tests and scripts work in temporary folders: not the user talking.
    if (!dir.isDirectory() || /^-(private-)?(tmp|var-folders)-/.test(dir.name)) continue;
    const folder = path.join(root, dir.name);
    for (const name of await fsp.readdir(folder).catch(() => [])) {
      if (!name.endsWith(".jsonl")) continue;
      const file = path.join(folder, name);
      const stat = await fsp.stat(file).catch(() => null);
      if (!stat?.isFile() || stat.mtimeMs < since) continue;
      for await (const line of userLines(file, '"type":"user"')) {
        let o;
        try {
          o = JSON.parse(line);
        } catch {
          continue;
        }
        if (o.type !== "user" || o.isMeta || o.isSidechain || o.isCompactSummary || o.message?.role !== "user") continue;
        if (o.origin && o.origin.kind !== "human") continue;
        if (["sdk", "system"].includes(o.promptSource)) continue;
        const text = textOf(o.message.content);
        if (said(text)) tally.add(text, Date.parse(o.timestamp), "claude", file);
      }
    }
  }
}

export async function codexMessages(root, tally, since) {
  const walk = async (dir) => {
    for (const entry of await fsp.readdir(dir, { withFileTypes: true }).catch(() => [])) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) await walk(file);
      else if (entry.name.endsWith(".jsonl")) {
        const stat = await fsp.stat(file).catch(() => null);
        if (!stat || stat.mtimeMs < since) continue;
        for await (const line of userLines(file, '"role":"user"')) {
          let o;
          try {
            o = JSON.parse(line);
          } catch {
            continue;
          }
          const p = o.type === "response_item" ? o.payload : null;
          if (p?.type !== "message" || p.role !== "user") continue;
          const text = textOf(p.content);
          if (said(text)) tally.add(text, Date.parse(o.timestamp), "codex", file);
        }
      }
    }
  };
  await walk(root);
}

export function defaultSources(home = os.homedir()) {
  return {
    wispr: path.join(home, "Library/Application Support/Wispr Flow/flow.sqlite"),
    claude: path.join(home, ".claude/projects"),
    codex: path.join(home, ".codex/sessions"),
    repos: path.join(home, "Developer"),
  };
}

// Every source -> ranked terms (at most VOCAB.entries) and how many messages each gave.
export async function mine({ sources = defaultSources(), days = VOCAB.days, now = Date.now(), words = englishWords() } = {}) {
  const since = now - days * 86400_000;
  const known = new Set();
  for (const entry of await fsp.readdir(sources.repos ?? "/nonexistent", { withFileTypes: true }).catch(() => []))
    if (entry.isDirectory() && /[-_]/.test(entry.name)) known.add(entry.name.toLowerCase());
  const tally = new Tally({ now, words, known });
  let dictionary = [];
  const db = sources.wispr ? await openWispr(sources.wispr).catch(() => null) : null;
  if (db)
    try {
      dictionary = wisprDictionary(db, words);
      wisprHistory(db, tally, since);
    } finally {
      db.close();
    }
  if (sources.claude) await claudeMessages(sources.claude, tally, since);
  if (sources.codex) await codexMessages(sources.codex, tally, since);
  const merged = new Map();
  for (const t of [...dictionary, ...tally.ranked()]) {
    const key = t.term.toLowerCase();
    const was = merged.get(key);
    if (!was) merged.set(key, { term: t.term, score: t.score, lastSeen: t.lastSeen, sources: [...t.sources] });
    else {
      was.score += t.score;
      was.sources = [...new Set([...was.sources, ...t.sources])];
      if (t.lastSeen > was.lastSeen) was.lastSeen = t.lastSeen;
    }
  }
  const terms = [...merged.values()].sort((a, b) => b.score - a.score).slice(0, VOCAB.entries);
  for (const t of terms) t.score = Math.round(t.score * 100) / 100;
  return { minedAt: new Date(now).toISOString(), messages: tally.bySource, dictionary: dictionary.length, terms };
}

// ---- The store ----

const empty = () => ({ version: 1, minedAt: null, entries: [], blocked: [] });
const round = (n) => Math.round(n * 100) / 100;
// Ties by the lowercase term in code point order, then lowercase before capitals: the same
// order in every locale and in Swift (Keyterms.swift VoiceDictionary.rank), unlike localeCompare.
const codePoints = (x, y) => {
  const a = [...x], b = [...y];
  for (let i = 0; i < Math.min(a.length, b.length); i++) if (a[i] !== b[i]) return a[i].codePointAt(0) - b[i].codePointAt(0);
  return a.length - b.length;
};
const swapCase = (t) => [...t].map((c) => (c === c.toLowerCase() ? c.toUpperCase() : c.toLowerCase())).join("");
export function rank(entries) {
  return [...entries].sort(
    (a, b) => b.pinned - a.pinned || b.weight - a.weight || codePoints(a.term.toLowerCase(), b.term.toLowerCase()) || codePoints(swapCase(a.term), swapCase(b.term)),
  );
}

// Words of a text for diffing: compared without case or edge punctuation.
// `end`: the word ends a sentence, so the next one is capitalized anyway.
const wordsOf = (text) =>
  String(text)
    .split(/\s+/)
    .map((token) => ({ raw: token.replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, ""), end: /[.!?:]["')\]]*$/.test(token) }))
    .filter((w) => w.raw)
    .map((w) => ({ ...w, key: w.raw.toLowerCase() }));

// What changed between the transcript and what was sent, as replaced runs (heard -> sent) and
// deleted runs. Pure insertions (words typed before or after) are left out. `start`: the sent
// run begins a sentence. Nothing when under half of a 4+ word transcript survives.
export function edits(heard, sent, max = 1500) {
  const a = wordsOf(heard), b = wordsOf(sent);
  if (!a.length || a.length > max || b.length > max) return [];
  const n = a.length, m = b.length;
  const lcs = Array.from({ length: n + 1 }, () => new Uint16Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) lcs[i][j] = a[i].key === b[j].key ? lcs[i + 1][j + 1] + 1 : Math.max(lcs[i + 1][j], lcs[i][j + 1]);
  // Most of the transcript gone: a rewrite or another message, not corrections of it.
  if (n >= 4 && lcs[0][0] * 2 < n) return [];
  const out = [];
  let i = 0, j = 0, del = [], ins = [], from = 0;
  const begins = (k) => k === 0 || b[k - 1].end;
  const flush = () => {
    if (del.length) out.push({ heard: del.map((w) => w.raw), sent: ins.map((w) => w.raw), start: begins(ins.length ? from : j) });
    del = [];
    ins = [];
  };
  while (i < n || j < m) {
    if (i < n && j < m && a[i].key === b[j].key) {
      // Same word, different case (linear -> Linear): a replacement of one word.
      flush();
      if (a[i].raw !== b[j].raw) out.push({ heard: [a[i].raw], sent: [b[j].raw], start: begins(j) });
      i++, j++;
    } else if (j < m && (i === n || lcs[i][j + 1] >= lcs[i + 1][j])) {
      if (!ins.length) from = j;
      ins.push(b[j++]);
    } else del.push(a[i++]);
  }
  flush();
  return out;
}

export class Vocabulary {
  constructor({ directory, now = Date.now, words } = {}) {
    Object.assign(this, { directory, now, words });
    this.file = path.join(directory, "vocabulary.json");
    this.mining = null;
  }
  // Read on each use (small; build.mjs or the seed CLI may have written it).
  load() {
    try {
      const data = JSON.parse(fs.readFileSync(this.file, "utf8"));
      const state = { ...empty(), ...data };
      state.entries = (Array.isArray(data.entries) ? data.entries : [])
        .filter((e) => typeof e?.term === "string" && normalizeTerm(e.term) === e.term)
        .map((e) => ({
          term: e.term,
          weight: Number(e.weight) || 0,
          sources: Array.isArray(e.sources) ? e.sources.filter((s) => typeof s === "string") : [],
          lastSeen: typeof e.lastSeen === "string" ? e.lastSeen : null,
          pinned: e.pinned === true,
          mined: Number(e.mined) || 0,
          boost: Number(e.boost) || 0,
        }));
      state.blocked = Array.isArray(data.blocked) ? data.blocked.filter((t) => typeof t === "string") : [];
      return state;
    } catch {
      return empty();
    }
  }
  save(state) {
    for (const e of state.entries) e.weight = round(e.mined + e.boost);
    state.entries = rank(state.entries).slice(0, VOCAB.entries);
    state.blocked = [...new Set(state.blocked.map((t) => t.toLowerCase()))].slice(-VOCAB.entries);
    fs.mkdirSync(this.directory, { recursive: true, mode: 0o700 });
    const temp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(temp, JSON.stringify(state, null, 1) + "\n", { mode: 0o600 });
    fs.renameSync(temp, this.file);
    return state;
  }
  view(state = this.load(), limit = VOCAB.view) {
    return {
      entries: rank(state.entries).slice(0, limit).map(({ term, weight, sources, lastSeen, pinned }) => ({ term, weight, sources, lastSeen, pinned })),
      total: state.entries.length,
      keyterms: keytermLimit(this.directory),
      minedAt: state.minedAt,
    };
  }
  // The dictionary's terms, best first, for one transcription; the first `pinned` are pinned.
  terms() {
    const entries = rank(this.load().entries);
    return { terms: entries.map((e) => e.term), pinned: entries.filter((e) => e.pinned).length };
  }
  // {add|remove|pin|unpin: term or [terms]} from the app.
  change(body) {
    const list = (v) => (v === undefined ? [] : Array.isArray(v) ? v : [v]);
    const asked = ["add", "remove", "pin", "unpin"].flatMap((op) => list(body?.[op]).map((t) => [op, t]));
    if (!asked.length || asked.length > 50) throw fail("Nothing to change.", 400);
    const state = this.load();
    for (const [op, raw] of asked) {
      const term = normalizeTerm(raw);
      if (!term) throw fail(`Not a term: ${String(raw).slice(0, 60)}`, 400);
      const key = term.toLowerCase();
      const at = state.entries.findIndex((e) => e.term.toLowerCase() === key);
      if (op === "remove") {
        if (at >= 0) state.entries.splice(at, 1);
        state.blocked.push(key);
      } else if (op === "add") {
        state.blocked = state.blocked.filter((t) => t !== key);
        const e = at >= 0 ? state.entries[at] : this.#entry(state, term);
        Object.assign(e, { term, pinned: true, boost: Math.max(e.boost, VOCAB.manual), lastSeen: new Date(this.now()).toISOString() });
        e.sources = [...new Set([...e.sources, "manual"])];
      } else if (at >= 0) state.entries[at].pinned = op === "pin";
      else throw fail(`Not in the dictionary: ${term}`, 404);
    }
    return this.view(this.save(state));
  }
  #entry(state, term) {
    const e = { term, weight: 0, sources: [], lastSeen: null, pinned: false, mined: 0, boost: 0 };
    state.entries.push(e);
    return e;
  }
  // The transcript Scribe gave and the text the user sent: what they typed over a misheard name is
  // learned, a dictionary term they deleted is demoted. Returns {learned, demoted}.
  learn(heard, sent) {
    const words = this.words ?? englishWords();
    const state = this.load();
    const find = (key) => state.entries.find((e) => e.term.toLowerCase() === key);
    const learned = new Set(), demoted = new Set();
    for (const edit of edits(heard, sent)) {
      if (edit.sent.length && edit.sent.length <= 3 && edit.heard.length <= 4) {
        // A word that isn't English, has capitals inside (ElevenLabs), or is capitalized where a
        // sentence doesn't start (linear -> Linear). Not "ask" -> "Ask" at the start.
        // Alice's -> Alice: the name, as mining keeps it.
        const sent = edit.sent.map((w) => w.replace(/['’]s$/u, ""));
        const term = normalizeTerm(sent.join(" "));
        const named = sent.some((w, k) => !isCommon(w, words) || /\p{Lu}/u.test(w.slice(1)) || (/^\p{Lu}/u.test(w) && (k > 0 || !edit.start)));
        if (term && named) learned.add(term);
      }
      // A dictionary term (or phrase) that came out where the user didn't want it.
      if (edit.heard.length <= 4)
        for (let len = Math.min(3, edit.heard.length); len >= 1; len--)
          for (let s = 0; s + len <= edit.heard.length; s++) {
            const key = edit.heard.slice(s, s + len).join(" ").toLowerCase();
            if (find(key) && !edit.sent.join(" ").toLowerCase().includes(key)) demoted.add(key);
          }
    }
    const at = new Date(this.now()).toISOString();
    for (const term of learned) {
      const key = term.toLowerCase();
      demoted.delete(key);
      state.blocked = state.blocked.filter((t) => t !== key);
      const e = find(key) ?? this.#entry(state, term);
      Object.assign(e, { term, boost: e.boost + VOCAB.learn, lastSeen: at });
      e.sources = [...new Set([...e.sources, "learned"])];
    }
    for (const key of demoted) {
      const e = find(key);
      e.boost -= VOCAB.demote;
      if (!e.pinned && e.mined + e.boost <= 0) {
        state.entries.splice(state.entries.indexOf(e), 1);
        state.blocked.push(key);
      }
    }
    if (learned.size || demoted.size) this.save(state);
    return { learned: [...learned], demoted: [...demoted] };
  }
  // A mining run's terms replace the mined part; boosts, pins and blocks stay.
  merge(result) {
    const state = this.load();
    const blocked = new Set(state.blocked);
    const byKey = new Map(state.entries.map((e) => [e.term.toLowerCase(), e]));
    for (const e of state.entries) {
      e.mined = 0;
      e.sources = e.sources.filter((s) => !MINED_SOURCES.has(s));
    }
    for (const t of result.terms ?? []) {
      const key = t.term.toLowerCase();
      if (blocked.has(key) || normalizeTerm(t.term) !== t.term) continue;
      let e = byKey.get(key);
      if (!e) byKey.set(key, (e = this.#entry(state, t.term)));
      e.mined = Number(t.score) || 0;
      e.sources = [...new Set([...e.sources, ...t.sources])];
      if (!e.lastSeen || t.lastSeen > e.lastSeen) e.lastSeen = t.lastSeen;
    }
    state.entries = state.entries.filter((e) => e.pinned || e.mined + e.boost > 0);
    state.minedAt = result.minedAt;
    return this.save(state);
  }
  // Mining in a child process (low priority, off this event loop) when the last run is stale.
  // `env`: for tests, a HOME whose sources the child mines.
  refresh({ force = false, env } = {}) {
    if (this.mining) return this.mining;
    const minedAt = Date.parse(this.load().minedAt ?? "");
    if (!force && Number.isFinite(minedAt) && this.now() - minedAt < VOCAB.stale) return Promise.resolve(null);
    this.mining = new Promise((resolve) => {
      const child = fork(fileURLToPath(import.meta.url), ["mine"], { stdio: ["ignore", "ignore", "ignore", "ipc"], env: { ...process.env, ...env } });
      try {
        os.setPriority(child.pid, 19);
      } catch {}
      let result = null;
      child.on("message", (m) => (result = m));
      child.on("exit", () => {
        this.mining = null;
        try {
          resolve(result?.terms ? (this.merge(result), result) : null);
        } catch {
          resolve(null);
        }
      });
    });
    return this.mining;
  }
}

// ---- Keyterms per job ----

// <data>/elevenlabs.json "keyterms": how many per transcription, 1-1000 (default 100).
// Cost (ElevenLabs): any keyterms add 20% to the transcription price; more than 100 bill each
// request as at least 20 s of audio, so a 5 s note costs 4x. Read per job: no restart.
export function keytermLimit(directory, fallback = 100) {
  try {
    const n = JSON.parse(fs.readFileSync(path.join(directory, "elevenlabs.json"), "utf8"))?.keyterms;
    return Number.isInteger(n) && n >= 1 && n <= 1000 ? n : fallback;
  } catch {
    return fallback;
  }
}

// One job's keyterms: pinned dictionary terms, the app's live vocabulary (spaces, chat titles:
// what's on screen now) up to half, the dictionary best first, then the rest of the app's.
// Deduped without case, each valid for Scribe, at most n.
export function pick(app, dictionary, n, pinned = 0) {
  const out = new Map();
  const add = (raw) => {
    const term = normalizeTerm(raw);
    if (term && out.size < n && !out.has(term.toLowerCase())) out.set(term.toLowerCase(), term);
  };
  dictionary.slice(0, pinned).forEach(add);
  app.slice(0, Math.ceil(n / 2)).forEach(add);
  dictionary.slice(pinned).forEach(add);
  app.forEach(add);
  return [...out.values()];
}

// `node vocab/vocabulary.mjs seed [--data DIR] [--days N] [--top N]`: mine now and merge into
// DIR/vocabulary.json (default ~/.config/voice-use). `mine`: as a forked child; result over IPC.
if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  const [command, ...rest] = process.argv.slice(2);
  const flag = (name, fallback) => {
    const at = rest.indexOf(`--${name}`);
    return at >= 0 ? rest[at + 1] : fallback;
  };
  if (command === "mine") {
    const result = await mine().catch(() => null);
    process.send?.(result ?? {});
    process.disconnect?.();
  } else if (command === "seed") {
    const directory = flag("data", path.join(os.homedir(), ".config/voice-use"));
    const started = Date.now();
    const result = await mine({ days: Number(flag("days", VOCAB.days)) });
    const state = new Vocabulary({ directory }).merge(result);
    const bySource = {};
    for (const e of state.entries) for (const s of e.sources) bySource[s] = (bySource[s] ?? 0) + 1;
    const top = Number(flag("top", 60));
    console.log(JSON.stringify({ seconds: (Date.now() - started) / 1000, messages: result.messages, wisprDictionary: result.dictionary, entries: state.entries.length, termsBySource: bySource, top: rank(state.entries).slice(0, top).map((e) => `${e.term} (${e.weight}; ${e.sources.join(",")})`) }, null, 1));
  } else {
    console.error("usage: vocabulary.mjs seed [--data DIR] [--days N] [--top N]");
    process.exit(2);
  }
}
