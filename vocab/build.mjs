#!/usr/bin/env node
// Builds the voice dictionary Voice Use sends to Scribe as keyterms, from your own data on this Mac:
//   node vocab/build.mjs [--no-mine] [--keyterms N] [--add TERM] [--remove TERM] [--dry-run] [--home DIR]
// 1. Picks the file the app reads: config.json "dictionary", else ~/.config/voice-use/vocabulary.json (created if missing).
// 2. Mines this Mac's Wispr Flow dictionary + history, Claude Code and Codex messages (90 days) with vocabulary.mjs.
// 3. Backs the file up (vocabulary.json.orig once, never touched again; vocabulary.json.bak-<time>, last 3 kept)
//    and swaps the new one in atomically, re-building once if another writer changed the file meanwhile.
// Node >= 22, no npm packages, no network. Only terms are written; nothing leaves the Mac.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { mine, defaultSources, normalizeTerm, Vocabulary, VOCAB } from "./vocabulary.mjs";

const MINED = new Set(["wispr-dictionary", "wispr-history", "claude", "codex", "repo"]);
const round = (n) => Math.round(n * 100) / 100;

function parseArgs(argv) {
  const opts = { mine: true, keyterms: null, add: [], remove: [], dryRun: false, home: os.homedir() };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i], value = () => {
      if (i + 1 >= argv.length) throw new Error(`${a} needs a value`);
      return argv[++i];
    };
    if (a === "--no-mine") opts.mine = false;
    else if (a === "--mine") opts.mine = true;
    else if (a === "--dry-run") opts.dryRun = true;
    else if (a === "--home") opts.home = path.resolve(value());
    else if (a === "--add") opts.add.push(value());
    else if (a === "--remove") opts.remove.push(value());
    else if (a === "--keyterms") {
      opts.keyterms = Number(value());
      if (!Number.isInteger(opts.keyterms) || opts.keyterms < 1 || opts.keyterms > 1000) throw new Error("--keyterms takes 1-1000");
    } else throw new Error(`unknown option ${a}\nusage: node vocab/build.mjs [--no-mine] [--keyterms N] [--add TERM] [--remove TERM] [--dry-run] [--home DIR]`);
  }
  return opts;
}

// {object} for a JSON file, {missing} when absent, {broken} when unreadable.
function readJson(file) {
  let text;
  try {
    text = fs.readFileSync(file, "utf8");
  } catch {
    return { missing: true };
  }
  try {
    return { object: JSON.parse(text), text };
  } catch {
    return { broken: true };
  }
}

function writeJson(file, object, dryRun) {
  if (dryRun) return;
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(temp, typeof object === "string" ? object : JSON.stringify(object, null, 2) + "\n", { mode: 0o600 });
  fs.renameSync(temp, file);
}

// The app's order (Config.swift): config.json "dictionary", then its own vocabulary.json.
// A relative "dictionary" resolves from the app's working directory, which is / when launched: mirror that.
function findTarget(home) {
  const configFile = path.join(home, ".config/voice-use/config.json");
  const config = readJson(configFile).object;
  const own = path.join(home, ".config/voice-use/vocabulary.json");
  const asked = typeof config?.dictionary === "string" ? config.dictionary.replace(/^~(?=\/|$)/, home) : null;
  const custom = asked === null ? null : path.resolve("/", asked);
  if (asked !== null && !path.isAbsolute(asked)) console.error(`note: config.json "dictionary" is relative, so the app looks for ${custom}; use an absolute or ~/ path`);
  if (custom && fs.existsSync(custom)) return { file: custom, kind: "config.json dictionary" };
  if (fs.existsSync(own)) return { file: own, kind: "own" };
  return { file: own, kind: "own", create: true };
}

// Files the app reads but vocabulary.mjs's store would drop: a plain ["term", ...] list (hand-written: kept as boost, in
// order) and import-wispr.sh entries with only a weight (mined ones count as mined, so re-mining refreshes them).
function upgrade(data) {
  if (Array.isArray(data)) {
    const terms = [...new Map(data.map(normalizeTerm).filter(Boolean).map((t) => [t.toLowerCase(), t])).values()];
    const entries = terms.map((term, i) => ({ term, sources: ["manual"], lastSeen: null, pinned: false, mined: 0, boost: round(VOCAB.manual - (10 * i) / terms.length) }));
    return { version: 1, minedAt: null, entries, blocked: [] };
  }
  for (const e of Array.isArray(data?.entries) ? data.entries : []) {
    if (!e || typeof e !== "object" || "mined" in e || "boost" in e) continue;
    const weight = Number(e.weight) || 0;
    const mined = Array.isArray(e.sources) && e.sources.length > 0 && e.sources.every((s) => MINED.has(s));
    Object.assign(e, { mined: mined ? weight : 0, boost: mined ? 0 : weight });
  }
  return data;
}

async function mineHere(home, vocab) {
  const sources = defaultSources(home);
  const sqlite = await import("node:sqlite").then(() => true, () => false);
  let wispr = "read";
  if (!fs.existsSync(sources.wispr)) wispr = "none";
  else if (!sqlite) wispr = "skipped (this node has no node:sqlite; use node >= 22.13)";
  if (wispr !== "read") sources.wispr = null;
  const result = await mine({ sources });
  // Wispr Flow gone (uninstalled, or no sqlite here): keep the Wispr dictionary terms it gave last time.
  if (wispr !== "read") {
    const have = new Set(result.terms.map((t) => t.term.toLowerCase()));
    for (const e of vocab.load().entries)
      if (e.sources.includes("wispr-dictionary") && e.mined > 0 && !have.has(e.term.toLowerCase()))
        result.terms.push({ term: e.term, score: e.mined, lastSeen: e.lastSeen ?? result.minedAt, sources: ["wispr-dictionary"] });
  }
  vocab.merge(result);
  const m = result.messages;
  return `${result.terms.length} terms (Wispr ${wispr === "read" ? `dictionary ${result.dictionary}, history ${m["wispr-history"] ?? 0}` : wispr}, Claude ${m.claude ?? 0}, Codex ${m.codex ?? 0} messages)`;
}

// <file>.orig: the file as it was before this kit first wrote it, kept for good (undo). Then a dated copy per
// write (milliseconds, so two quick runs never share a name), last 3 kept.
// A file this kit creates gets an empty .orig (restoring it = no dictionary, as before).
function backup(file, dryRun) {
  if (dryRun) return null;
  const exists = fs.existsSync(file);
  const keep = (copy) => {
    fs.copyFileSync(file, copy, fs.constants.COPYFILE_EXCL);
    fs.chmodSync(copy, 0o600);
  };
  if (!fs.existsSync(`${file}.orig`)) exists ? keep(`${file}.orig`) : writeJson(`${file}.orig`, { version: 1, minedAt: null, entries: [], blocked: [] });
  if (!exists) return null;
  const stamp = new Date().toISOString().replace(/[-:.]/g, "");
  const copy = `${file}.bak-${stamp}`;
  keep(copy);
  const prefix = path.basename(file) + ".bak-";
  const old = fs.readdirSync(path.dirname(file)).filter((n) => n.startsWith(prefix) && /^\d{8}T\d{6}(\d{3})?Z$/.test(n.slice(prefix.length))).sort();
  for (const name of old.slice(0, -3)) fs.rmSync(path.join(path.dirname(file), name));
  return copy;
}

// --keyterms N goes to config.json (the app reads it). Without it config.json is left alone (the app uses 100).
function keyterms(home, target, asked, dryRun) {
  const configFile = path.join(home, ".config/voice-use/config.json");
  const config = readJson(configFile);
  const notes = config.broken ? [`${configFile} is not valid JSON, left alone (the app ignores it too)`] : [];
  const set = (file, json, n) => {
    if (json === config && config.broken) return;
    if (json.broken) return notes.push(`${file} is not valid JSON, left alone`);
    writeJson(file, { ...(json.object ?? {}), keyterms: n }, dryRun);
    json.object = { ...(json.object ?? {}), keyterms: n };
  };
  if (asked) set(configFile, config, asked);
  // What the app will use (Config.swift): config.json, else 100.
  const ok = (n) => Number.isInteger(n) && n >= 1 && n <= 1000;
  if (ok(config.object?.keyterms)) return { n: config.object.keyterms, from: "config.json", notes };
  return { n: 100, from: "default", notes };
}

const termsOf = (text) => {
  const data = text ? JSON.parse(text) : [];
  const list = Array.isArray(data) ? data.map((term) => ({ term })) : Array.isArray(data.entries) ? data.entries : [];
  return new Map(list.filter((e) => typeof e?.term === "string").map((e) => [e.term.toLowerCase(), e]));
};
const tilde = (file, home) => (file.startsWith(home + "/") ? "~" + file.slice(home.length) : file);

// One build on a staging copy of `before` (the target's {object, text}); returns the new text and report lines.
async function build(before, opts) {
  const stage = fs.mkdtempSync(path.join(os.tmpdir(), "voice-use-vocab-"));
  try {
    const vocab = new Vocabulary({ directory: stage });
    if (before.object) fs.writeFileSync(vocab.file, JSON.stringify(upgrade(before.object)));
    const lines = [`mined: ${opts.mine ? await mineHere(opts.home, vocab) : "skipped (--no-mine)"}`];
    if (opts.add.length || opts.remove.length) vocab.change({ add: opts.add, remove: opts.remove });
    // Saved even with nothing to change, so the file comes out in the store's own format.
    vocab.save(vocab.load());
    return { after: fs.readFileSync(vocab.file, "utf8"), lines };
  } finally {
    fs.rmSync(stage, { recursive: true, force: true });
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const { home, dryRun } = opts;
  const target = findTarget(home);
  const lines = [`vocabulary: ${tilde(target.file, home)} (${target.create ? "new" : target.kind})`];

  // Another writer (a second run, an editor) may change the file while we build: if the file changed under us, build again from the new version; twice in a row means a busy writer, so stop.
  let before, after;
  for (let attempt = 1; ; attempt++) {
    before = readJson(target.file);
    if (before.broken) throw new Error(`${target.file} is not valid JSON; fix or move it, then run again`);
    const built = await build(before, opts);
    after = built.after;
    if (readJson(target.file).text === before.text) {
      lines.push(...built.lines);
      break;
    }
    if (attempt === 2) throw new Error(`${target.file} keeps changing while this runs; nothing written, run again`);
  }

  const old = termsOf(before.text), now = termsOf(after);
  const gained = [...now.keys()].filter((k) => !old.has(k)), lost = [...old.keys()].filter((k) => !now.has(k));
  const changed = !before.text || JSON.stringify(JSON.parse(before.text)) !== JSON.stringify(JSON.parse(after));
  let saved = "unchanged";
  if (changed) {
    const copy = backup(target.file, dryRun);
    writeJson(target.file, after, dryRun);
    saved = `${dryRun ? "would write" : "written"}${copy ? `, backup ${path.basename(copy)}` : ""}`;
  }
  lines.push(`total: ${now.size} terms (+${gained.length} -${lost.length}), ${saved}`);
  if (dryRun) {
    const show = (keys, map) => keys.slice(0, 8).map((k) => map.get(k).term).join(", ") + (keys.length > 8 ? ", ..." : "");
    if (gained.length) lines.push(`  + ${show(gained, now)}`);
    if (lost.length) lines.push(`  - ${show(lost, old)}`);
  }
  const k = keyterms(home, target, opts.keyterms, dryRun);
  lines.push(`keyterms: ${k.n} (${k.from})${k.n > 100 ? ", over 100: every clip is billed as at least 20 s" : ""}${dryRun ? " [dry run: nothing written]" : ""}`, ...k.notes);
  console.log(lines.join("\n"));
}

main().catch((error) => {
  console.error(`build.mjs: ${error.message}`);
  process.exit(1);
});
