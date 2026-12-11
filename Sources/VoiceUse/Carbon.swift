import AppKit
import AVFoundation

/// The Carbon re-check, off unless config.json {"carbonRecheck": true}: Scribe's text pastes at once as always; then, for
/// clips of at least `carbonMinSeconds` (30), Gemini 4 Carbon (through OpenRouter) hears the clip with the whole
/// dictionary and Scribe's draft, and fixes misheard names. The fix lands in history, on the clipboard (only if the
/// draft is still there) and in the app (only when the draft is still in the focused text field exactly once).
/// Any failure keeps Scribe's text, silently. The key and the audio go only to openrouter.ai; neither is logged.
enum Carbon {
    static let api = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let model = "google/gemini-4-carbon"
    static let defaultMinSeconds = 30.0
    /// At most this many dictionary terms go in the prompt.
    static let maxTerms = 1000
    /// Where requests go. `VOICE_USE_CARBON_URL` points tests at a local mock; only localhost is accepted.
    static var endpoint: URL {
        if let custom = ProcessInfo.processInfo.environment["VOICE_USE_CARBON_URL"], let url = URL(string: custom),
           ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") { return url }
        return api
    }

    enum Failure: Error, Equatable { case audio, status(Int), unreachable, noText }

    /// Only an OpenRouter key ("sk-or-...", printable, 20-200 long). Any other key (a Google "AIza..." one
    /// included) is refused, so the clip can only ever go to OpenRouter on the paid key it was given.
    static func validKey(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), key.hasPrefix("sk-or-"),
              key.range(of: #"^[\x21-\x7e]{20,200}$"#, options: .regularExpression) != nil else { return nil }
        return key
    }

    static let rules = "Change ONLY words that are misheard names, products, companies or technical terms, so they match the dictionary spelling. "
        + "Keep every other word, the punctuation and the order exactly as in the draft. Output only the final text: no quotes, no notes."

    static func prompt(draft: String, dictionary: [String]) -> String {
        "This is a voice dictation and a fast draft transcript of it. Listen to the audio and correct the draft. \(rules)\n"
            + "Dictionary (names the speaker often says): \(dictionary.prefix(maxTerms).joined(separator: ", "))\n\nDraft:\n\(draft)"
    }

    /// The chat completion body: one user turn with the prompt and the clip as base64 WAV.
    static func body(wav: Data, draft: String, dictionary: [String]) -> Data {
        let object: [String: Any] = [
            "model": model,
            "temperature": 0,
            "reasoning": ["effort": "low"],
            "messages": [["role": "user", "content": [
                ["type": "text", "text": prompt(draft: draft, dictionary: dictionary)],
                ["type": "input_audio", "input_audio": ["data": wav.base64EncodedString(), "format": "wav"]],
            ]]],
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// Ephemeral, no redirects (the key never follows one), 20 s for the whole call.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: CarbonNoRedirects(), delegateQueue: nil)
    }()

    /// One call: Carbon's text (fences and surrounding whitespace stripped), or a Failure. No retries.
    static func call(wav: Data, draft: String, dictionary: [String], key: String, to endpoint: URL = Carbon.endpoint,
                     session: URLSession = Carbon.session) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data: Data, raw: URLResponse
        do { (data, raw) = try await session.upload(for: request, from: body(wav: wav, draft: draft, dictionary: dictionary)) }
        catch { throw Failure.unreachable }
        guard let http = raw as? HTTPURLResponse else { throw Failure.unreachable }
        guard (200...299).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        struct Answer: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message? }
            let choices: [Choice]?
        }
        guard let text = (try? JSONDecoder().decode(Answer.self, from: data))?.choices?.first?.message?.content else { throw Failure.noText }
        return clean(text)
    }

    static func clean(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            t = t.replacingOccurrences(of: #"^```\w*\n?"#, with: "", options: .regularExpression)
            t = t.replacingOccurrences(of: #"\n?```$"#, with: "", options: .regularExpression)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Carbon's text when it is a name fix, not a rewrite: not empty, not the draft, and within 0.8x-1.25x its length.
    static func accept(draft: String, fixed: String) -> String? {
        let fixed = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixed.isEmpty, fixed != draft, !draft.isEmpty else { return nil }
        let ratio = Double(fixed.count) / Double(draft.count)
        return (0.8...1.25).contains(ratio) ? fixed : nil
    }

    /// The whole re-check for one clip: the fixed text, or nil (failure, no change, or a rewrite). Logs one line
    /// per call to ~/Library/Logs/Voice Use/carbon.jsonl: timings and outcome only, never text, audio or key.
    static func recheck(audio: URL, draft: String, dictionary: [String], key: String, to endpoint: URL = Carbon.endpoint,
                        session: URLSession = Carbon.session) async -> String? {
        let started = Date()
        var outcome = "unchanged"
        defer { Log(at: ISO8601DateFormatter().string(from: started), ms: Int(Date().timeIntervalSince(started) * 1000), outcome: outcome).append() }
        do {
            let wav = try wav(from: audio)
            let fixed = try await call(wav: wav, draft: draft, dictionary: dictionary, key: key, to: endpoint, session: session)
            guard let accepted = accept(draft: draft, fixed: fixed) else { outcome = fixed == draft ? "unchanged" : "rejected"; return nil }
            outcome = "fixed"
            return accepted
        } catch {
            outcome = "error: \(error)"
            return nil
        }
    }

    struct Log: Codable {
        var at: String; var ms: Int; var outcome: String
        static let file = Config.logs.appendingPathComponent("carbon.jsonl")
        func append() {
            try? FileManager.default.createDirectory(at: Config.logs, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(self) else { return }
            if let handle = try? FileHandle(forWritingTo: Self.file) { handle.seekToEndOfFile(); handle.write(data + Data("\n".utf8)); try? handle.close() }
            else { try? (data + Data("\n".utf8)).write(to: Self.file) }
        }
    }

    // MARK: - Audio

    /// The m4a as 16 kHz mono 16-bit WAV (OpenRouter's input_audio takes wav; ~32 KB per second).
    static func wav(from url: URL, rate: Double = 16_000) throws -> Data {
        let file = try AVAudioFile(forReading: url)
        let input = file.processingFormat
        guard file.length > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output),
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(file.length)) else { throw Failure.audio }
        try file.read(into: source)
        let capacity = AVAudioFrameCount(Double(source.frameLength) * rate / input.sampleRate) + 4096
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { throw Failure.audio }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: target, error: &error) { _, state in
            if fed { state.pointee = .endOfStream; return nil }
            fed = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, let samples = target.int16ChannelData else { throw Failure.audio }
        let pcm = Data(bytes: samples[0], count: Int(target.frameLength) * 2)
        return header(dataBytes: pcm.count, rate: Int(rate)) + pcm
    }

    static func header(dataBytes: Int, rate: Int, channels: Int = 1, bits: Int = 16) -> Data {
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(Data("RIFF".utf8)); u32(36 + dataBytes); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(channels); u32(rate); u32(rate * channels * bits / 8); u16(channels * bits / 8); u16(bits)
        d.append(Data("data".utf8)); u32(dataBytes)
        return d
    }

    // MARK: - In place

    /// Where `needle` sits in `text` (UTF-16 offsets, as AX counts), only when it occurs exactly once.
    static func uniqueRange(of needle: String, in text: String) -> NSRange? {
        guard !needle.isEmpty else { return nil }
        let ns = text as NSString
        let first = ns.range(of: needle)
        guard first.location != NSNotFound else { return nil }
        let after = first.location + 1
        let again = ns.range(of: needle, options: [], range: NSRange(location: after, length: ns.length - after))
        return again.location == NSNotFound ? first : nil
    }

    /// Swaps `old` for `new` in the focused text field of `target`, only when: Accessibility is granted, the focused
    /// element belongs to that app, its value holds `old` exactly once, and afterwards it reads exactly as expected.
    /// The caret is put back where it was (shifted when it sat after the fix). Anything else: the app is left alone.
    @MainActor
    static func replaceInApp(old: String, new: String, target: NSRunningApplication?) -> Bool {
        guard Hotkey.trusted, let target, !target.isTerminated, NSWorkspace.shared.frontmostApplication == target else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let focused,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.2)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == target.processIdentifier else { return false }
        func value() -> String? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success ? v as? String : nil
        }
        guard let before = value(), let range = uniqueRange(of: old, in: before) else { return false }
        var selection: CFRange?
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success, let raw,
           CFGetTypeID(raw) == AXValueGetTypeID() {
            var r = CFRange(); if AXValueGetValue(raw as! AXValue, .cfRange, &r) { selection = r }
        }
        var span = CFRange(location: range.location, length: range.length)
        guard let spanValue = AXValueCreate(.cfRange, &span),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, spanValue) == .success,
              AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, new as CFString) == .success else {
            restore(element, selection)
            return false
        }
        let expected = (before as NSString).replacingCharacters(in: range, with: new)
        let ok = value() == expected
        if var caret = selection {
            if caret.location >= range.location + range.length { caret.location += (new as NSString).length - range.length }
            restore(element, ok ? caret : selection)
        }
        return ok
    }

    @MainActor
    private static func restore(_ element: AXUIElement, _ selection: CFRange?) {
        guard var r = selection, let v = AXValueCreate(.cfRange, &r) else { return }
        AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, v)
    }
}

private final class CarbonNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}
