// namebench Apple baseline: transcribe every audio clip in a folder with Apple's
// on-device speech recognition and write one JSON result per clip.
//
// Engines:
//   speech     SpeechAnalyzer + SpeechTranscriber (macOS 26+, new on-device model)
//   dictation  SpeechAnalyzer + DictationTranscriber (macOS 26+, dictation model)
//
// Custom vocabulary is passed as AnalysisContext.contextualStrings[.general].
// Observed on macOS 27.2: DictationTranscriber uses it, SpeechTranscriber ignores it.
//
// Usage:
//   apple-stt --audio <dir> --out <dir> --model <name> --label <text>
//             [--engine speech|dictation] [--vocab vocab.json] [--clips clips.jsonl] [--only d01,d02]
//
// --vocab  JSON array of strings used as contextual strings for every clip.
// --clips  JSONL with {"id": "<clip>", "vocab": [...]}; a clip's own "vocab" list
//          is used for that clip, falling back to --vocab when absent.
import AVFoundation
import Foundation
import Speech

struct Options {
    var audioDir = ""
    var outRoot = ""
    var model = ""
    var label = ""
    var engine = "dictation"
    var vocabPath: String?
    var clipsPath: String?
    var only: Set<String>?
    var locale = "en-US"
}

struct ClipResult: Encodable {
    let model: String
    let clip: String
    let secs: Double
    let ms: Int
    let usd: Int
    let text: String
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func parseOptions() -> Options {
    var o = Options()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        guard let v = it.next() else { fail("missing value for \(a)") }
        switch a {
        case "--audio": o.audioDir = v
        case "--out": o.outRoot = v
        case "--model": o.model = v
        case "--label": o.label = v
        case "--engine": o.engine = v
        case "--vocab": o.vocabPath = v
        case "--clips": o.clipsPath = v
        case "--only": o.only = Set(v.split(separator: ",").map(String.init))
        case "--locale": o.locale = v
        default: fail("unknown argument \(a)")
        }
    }
    if o.audioDir.isEmpty || o.outRoot.isEmpty || o.model.isEmpty || o.label.isEmpty {
        fail("usage: apple-stt --audio <dir> --out <dir> --model <name> --label <text> [--engine speech|dictation] [--vocab vocab.json] [--clips clips.jsonl] [--only d01,d02]")
    }
    return o
}

// MARK: SpeechAnalyzer engines

func ensureAssets(_ modules: [any SpeechModule]) async throws {
    let status = await AssetInventory.status(forModules: modules)
    log("asset status: \(status)")
    if status != .installed, let req = try await AssetInventory.assetInstallationRequest(supporting: modules) {
        log("downloading on-device speech assets...")
        try await req.downloadAndInstall()
    }
}

typealias Transcribe = (URL, [String]) async throws -> String

func analyze<M: SpeechModule>(_ module: M, file: URL, vocab: [String],
                              text: @escaping @Sendable (M.Result) -> String) async throws -> String {
    let collector = Task { () throws -> String in
        var parts: [String] = []
        for try await r in module.results where r.isFinal {
            parts.append(text(r))
        }
        return parts.joined()
    }
    let context = AnalysisContext()
    if !vocab.isEmpty { context.contextualStrings[.general] = vocab }
    let audio = try AVAudioFile(forReading: file)
    let analyzer = try await SpeechAnalyzer(
        inputAudioFile: audio, modules: [module],
        options: .init(priority: .userInitiated, modelRetention: .processLifetime),
        analysisContext: context, finishAfterFile: true)
    let out = try await collector.value
    withExtendedLifetime(analyzer) {}
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

func makeTranscribe(engine: String, locale: Locale) async throws -> Transcribe {
    switch engine {
    case "speech":
        guard SpeechTranscriber.isAvailable else { fail("SpeechTranscriber is not available on this device") }
        guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { fail("locale not supported") }
        try await ensureAssets([SpeechTranscriber(locale: loc, preset: .transcription)])
        return { url, vocab in
            let m = SpeechTranscriber(locale: loc, preset: .transcription)
            return try await analyze(m, file: url, vocab: vocab) { String($0.text.characters) }
        }
    case "dictation":
        guard let loc = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { fail("locale not supported") }
        func make() -> DictationTranscriber {
            DictationTranscriber(locale: loc, contentHints: [], transcriptionOptions: [.punctuation],
                                 reportingOptions: [], attributeOptions: [])
        }
        try await ensureAssets([make()])
        return { url, vocab in
            try await analyze(make(), file: url, vocab: vocab) { String($0.text.characters) }
        }
    default:
        fail("unknown engine \(engine)")
    }
}

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func audioSeconds(_ url: URL) throws -> Double {
    let f = try AVAudioFile(forReading: url)
    return Double(f.length) / f.fileFormat.sampleRate
}

// MARK: main

let opts = parseOptions()
let fm = FileManager.default
let audioURL = URL(fileURLWithPath: opts.audioDir)
let outDir = URL(fileURLWithPath: opts.outRoot).appendingPathComponent(opts.model)
try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

var vocab: [String] = []
if let p = opts.vocabPath {
    let data = try Data(contentsOf: URL(fileURLWithPath: p))
    guard let arr = try JSONSerialization.jsonObject(with: data) as? [String] else { fail("vocab must be a JSON array of strings") }
    vocab = arr
}
var clipVocab: [String: [String]] = [:]
if let p = opts.clipsPath {
    for line in try String(contentsOfFile: p, encoding: .utf8).split(whereSeparator: \.isNewline) {
        guard let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = obj["id"] as? String else { continue }
        if let v = obj["vocab"] as? [String] { clipVocab[id] = v }
    }
}
func vocabFor(_ clip: String) -> [String] { clipVocab[clip] ?? vocab }

try opts.label.write(to: outDir.appendingPathComponent("LABEL"), atomically: true, encoding: .utf8)
try (vocab.isEmpty && clipVocab.isEmpty ? "none" : "contextual strings").write(to: outDir.appendingPathComponent("VOCAB"), atomically: true, encoding: .utf8)

let exts: Set<String> = ["m4a", "wav", "mp3", "aac", "caf", "flac", "aiff"]
let clips = try fm.contentsOfDirectory(at: audioURL, includingPropertiesForKeys: nil)
    .filter { exts.contains($0.pathExtension.lowercased()) }
    .filter { opts.only?.contains($0.deletingPathExtension().lastPathComponent) ?? true }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
guard !clips.isEmpty else { fail("no audio clips found in \(opts.audioDir)") }

log("engine=\(opts.engine) model=\(opts.model) clips=\(clips.count) vocab=\(vocab.count) perClipVocab=\(clipVocab.count)")
let transcribe = try await makeTranscribe(engine: opts.engine, locale: Locale(identifier: opts.locale))

// Warm-up (not recorded) so the first clip's latency does not include model loading.
_ = try? await transcribe(clips[0], vocabFor(clips[0].deletingPathExtension().lastPathComponent))

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
for url in clips {
    let clip = url.deletingPathExtension().lastPathComponent
    let secs = try audioSeconds(url)
    let t0 = DispatchTime.now().uptimeNanoseconds
    let text = try await transcribe(url, vocabFor(clip))
    let ms = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
    let r = ClipResult(model: opts.model, clip: clip, secs: (secs * 1000).rounded() / 1000, ms: ms, usd: 0, text: text)
    try encoder.encode(r).write(to: outDir.appendingPathComponent("\(clip).json"))
    log("\(clip) \(ms)ms: \(text)")
}
log("done: \(clips.count) clips -> \(outDir.path)")
