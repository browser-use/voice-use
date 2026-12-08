// node --test vocab/build.test.mjs   (build.mjs end to end in a temp HOME; never touches the real ~)
import { test, after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));

const homes = [];
after(() => homes.forEach((home) => fs.rmSync(home, { recursive: true, force: true })));

// A HOME with Claude Code and Codex chats that say Zorblax and Quuxify often enough to be mined.
function makeHome() {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "vocab-test-"));
  homes.push(home);
  const now = Date.now();
  const said = ["Can you ask Zorblax to look at the Quuxify deploy before lunch", "The Quuxify numbers look off again, tell Zorblax please", "Zorblax says Quuxify is fine now, ship it"];
  const claude = path.join(home, ".claude/projects/-Users-dev-work");
  fs.mkdirSync(claude, { recursive: true });
  fs.writeFileSync(path.join(claude, "a.jsonl"), said.map((text, i) => JSON.stringify({ type: "user", timestamp: new Date(now - i * 60_000).toISOString(), message: { role: "user", content: text } })).join("\n") + "\n");
  const codex = path.join(home, ".codex/sessions/2026/11/17");
  fs.mkdirSync(codex, { recursive: true });
  const codexSaid = ["Rename the Quuxify job so Zorblax can find it later today", "Did Zorblax merge the Quuxify change yet or not"];
  fs.writeFileSync(path.join(codex, "rollout.jsonl"), codexSaid.map((text) => JSON.stringify({ timestamp: new Date(now).toISOString(), type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text }] } })).join("\n") + "\n");
  return home;
}

function run(home, args = []) {
  const r = spawnSync(process.execPath, [path.join(here, "build.mjs"), "--home", home, ...args], { encoding: "utf8", env: { HOME: home, PATH: "/usr/bin:/bin" } });
  assert.equal(r.status, 0, r.stderr + r.stdout);
  return r.stdout;
}

const read = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const byTerm = (file) => new Map(read(file).entries.map((e) => [e.term, e]));
const own = (home) => path.join(home, ".config/voice-use/vocabulary.json");
const config = (home) => path.join(home, ".config/voice-use/config.json");
const mode = (file) => fs.statSync(file).mode & 0o777;

// A HOME whose own vocabulary.json already holds a pin, a correction, a mined word and a blocked term.
function existingHome() {
  const home = makeHome();
  const file = own(home);
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const entry = (term, o) => ({ term, weight: (o.mined ?? 0) + (o.boost ?? 0), sources: o.sources, lastSeen: null, pinned: o.pinned ?? false, mined: o.mined ?? 0, boost: o.boost ?? 0 });
  const state = {
    version: 1,
    minedAt: "2026-11-10T00:00:00.000Z",
    entries: [
      entry("Pinny", { boost: 50, pinned: true, sources: ["manual"] }),
      entry("Boosty", { boost: 25, sources: ["learned"] }),
      entry("Minedy", { mined: 5, sources: ["claude"] }),
    ],
    blocked: ["quuxify", "badword"],
  };
  fs.writeFileSync(file, JSON.stringify(state, null, 1) + "\n", { mode: 0o600 });
  fs.writeFileSync(config(home), JSON.stringify({ apiKey: "fake-key-for-testing", keyterms: 200 }), { mode: 0o600 });
  return { home, file };
}

test("fresh user: creates the app's own vocabulary with mined terms, config.json untouched", () => {
  const home = makeHome();
  const out = run(home);
  const terms = byTerm(own(home));
  assert.ok(terms.get("Zorblax")?.mined > 0, "mined from Claude/Codex");
  assert.deepEqual(terms.get("Zorblax").sources.sort(), ["claude", "codex"]);
  assert.ok(terms.get("Quuxify")?.sources.includes("claude"));
  assert.equal(fs.existsSync(config(home)), false, "keyterms left at the app's default");
  assert.equal(mode(own(home)), 0o600);
  assert.equal(mode(path.dirname(own(home))), 0o700);
  assert.match(out, /vocabulary: ~\/\.config\/voice-use\/vocabulary\.json \(new\)/);
  assert.match(out, /keyterms: 100 \(default\)/);
});

test("existing file: merged in place, boosts/pins/blocks kept, mined words added, .orig and one backup", () => {
  const { home, file } = existingHome();
  const configBefore = fs.readFileSync(config(home), "utf8");
  const out = run(home);
  const terms = byTerm(file);
  assert.equal(terms.get("Pinny").pinned, true);
  assert.equal(terms.get("Boosty").boost, 25);
  assert.equal(terms.has("Minedy"), false, "a mined-only word no longer seen goes on re-mining");
  assert.ok(terms.get("Zorblax")?.mined > 0, "mined");
  assert.equal(terms.has("Quuxify"), false, "blocked stays blocked");
  assert.deepEqual(read(file).blocked, ["quuxify", "badword"]);
  assert.equal(fs.readdirSync(path.dirname(file)).filter((n) => n.startsWith("vocabulary.json.bak-")).length, 1);
  assert.equal(read(file + ".orig").entries.length, 3, "the pre-kit file kept as .orig");
  assert.equal(fs.readFileSync(config(home), "utf8"), configBefore, "config.json untouched without --keyterms");
  assert.match(out, /vocabulary: ~\/\.config\/voice-use\/vocabulary\.json \(own\)/);
  assert.match(out, /keyterms: 200 \(config\.json\)/);
});

test("--keyterms sets config.json, keeping the key", () => {
  const { home } = existingHome();
  run(home, ["--keyterms", "300"]);
  assert.deepEqual(read(config(home)), { apiKey: "fake-key-for-testing", keyterms: 300 });
  assert.equal(mode(config(home)), 0o600);
});

test("backups: two runs in one second keep both, .orig survives rotation, a new file gets an empty .orig", () => {
  const home = makeHome();
  run(home, ["--no-mine"]);
  assert.deepEqual(read(own(home) + ".orig").entries, [], "the kit created it: before = no dictionary");
  for (const word of ["Alpha", "Beta", "Gamma", "Delta"]) run(home, ["--no-mine", "--add", word]);
  const names = fs.readdirSync(path.dirname(own(home)));
  assert.equal(names.filter((n) => n.startsWith("vocabulary.json.bak-")).length, 3, "last 3 kept");
  assert.ok(names.includes("vocabulary.json.orig"));
  assert.deepEqual(read(own(home) + ".orig").entries, []);
});

test("re-run is idempotent", () => {
  const { home, file } = existingHome();
  run(home, ["--no-mine"]);
  const first = fs.readFileSync(file, "utf8");
  assert.match(run(home, ["--no-mine"]), /unchanged/);
  assert.equal(fs.readFileSync(file, "utf8"), first);

  const fresh = makeHome();
  run(fresh);
  const a = byTerm(own(fresh));
  run(fresh);
  const b = byTerm(own(fresh));
  assert.deepEqual([...b.keys()].sort(), [...a.keys()].sort());
  for (const [term, e] of a) {
    assert.deepEqual([b.get(term).sources, b.get(term).boost, b.get(term).pinned], [e.sources, e.boost, e.pinned], term);
    assert.ok(Math.abs(b.get(term).weight - e.weight) <= 0.02, term);
  }
});

test("--dry-run writes nothing", () => {
  const fresh = makeHome();
  const out = run(fresh, ["--dry-run"]);
  assert.equal(fs.existsSync(path.join(fresh, ".config")), false);
  assert.match(out, /would write/);
  assert.match(out, /\+ .*Zorblax/);

  const { home, file } = existingHome();
  const before = fs.readdirSync(path.dirname(file)).map((n) => [n, fs.readFileSync(path.join(path.dirname(file), n), "utf8")]);
  run(home, ["--dry-run", "--keyterms", "500"]);
  assert.deepEqual(fs.readdirSync(path.dirname(file)).map((n) => [n, fs.readFileSync(path.join(path.dirname(file), n), "utf8")]), before);
  assert.equal(read(config(home)).keyterms, 200);
});

test("own plain-list file is kept (as hand-added terms), --add pins a word, --remove drops one", () => {
  const home = makeHome();
  fs.mkdirSync(path.dirname(own(home)), { recursive: true });
  fs.writeFileSync(own(home), JSON.stringify(["Tinybird", "acme-cloud"]));
  fs.writeFileSync(config(home), JSON.stringify({ apiKey: "fake-key-for-testing", keyterms: 120 }));
  run(home, ["--no-mine", "--add", "Kubrix"]);
  let terms = byTerm(own(home));
  assert.ok(terms.get("Tinybird").boost > terms.get("acme-cloud").boost);
  assert.equal(terms.get("Kubrix").pinned, true);
  assert.deepEqual(read(config(home)), { apiKey: "fake-key-for-testing", keyterms: 120 }, "existing keyterms kept");
  run(home, ["--no-mine", "--remove", "acme-cloud"]);
  terms = byTerm(own(home));
  assert.equal(terms.has("acme-cloud"), false);
  assert.ok(terms.has("Tinybird") && terms.has("Kubrix"));
});

test("Wispr Flow: its dictionary and history are mined; import-wispr.sh terms survive once Wispr is gone", async () => {
  const { DatabaseSync } = await import("node:sqlite");
  const home = makeHome();
  const wispr = path.join(home, "Library/Application Support/Wispr Flow");
  fs.mkdirSync(wispr, { recursive: true });
  const db = new DatabaseSync(path.join(wispr, "flow.sqlite"));
  db.exec(`CREATE TABLE Dictionary (phrase TEXT, replacement TEXT, frequencyUsed INT, manualEntry INT, lastUsed TEXT, modifiedAt TEXT, isDeleted INT, isSnippet INT);
    CREATE TABLE History (editedText TEXT, formattedText TEXT, asrText TEXT, timestamp TEXT, isArchived INT);
    INSERT INTO Dictionary VALUES ('fluxbo', 'Fluxbo', 4, 1, NULL, '2026-11-01 10:00:00.000 +00:00', 0, 0);`);
  const at = (min) => new Date(Date.now() - min * 60_000).toISOString().replace("T", " ").replace("Z", " +00:00");
  const insert = db.prepare("INSERT INTO History VALUES (NULL, ?, NULL, ?, 0)");
  ["Send the Grindle report to the whole team today", "Grindle looks good to me, ship it now", "Can we move Grindle to next week please"].forEach((t, i) => insert.run(t, at(i + 1)));
  db.close();
  // What scripts/import-wispr.sh writes: weight only, no mined/boost.
  fs.mkdirSync(path.dirname(own(home)), { recursive: true });
  fs.writeFileSync(own(home), JSON.stringify({ version: 1, minedAt: null, entries: [{ term: "Oldwisp", weight: 30, sources: ["wispr-dictionary"], lastSeen: null, pinned: false }], blocked: [] }));
  run(home);
  let terms = byTerm(own(home));
  assert.deepEqual(terms.get("Fluxbo").sources, ["wispr-dictionary"]);
  assert.equal(terms.get("Fluxbo").mined, 34);
  assert.deepEqual(terms.get("Grindle").sources, ["wispr-history"]);
  assert.equal(terms.has("Oldwisp"), false, "Wispr's database is the truth while it is there");

  fs.rmSync(wispr, { recursive: true });
  run(home);
  terms = byTerm(own(home));
  assert.equal(terms.get("Fluxbo").mined, 34, "kept after Wispr Flow is deleted");
});
