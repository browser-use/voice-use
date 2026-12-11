import Foundation

/// ElevenLabs Scribe speech-to-text, one multipart POST per clip:
/// scribe_v2 (config.json "model" may pick scribe_v3), no_verbatim, no audio events, no timestamps, language detected, keyterms as repeated fields.
/// The key and the audio go only to api.elevenlabs.io; neither is logged.
enum Scribe {
    static let api = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    /// Where requests go. `VOICE_USE_SCRIBE_URL` points tests at a local mock; only localhost is accepted, so a
    /// stray variable can never send the key and the audio elsewhere.
    static var endpoint: URL {
        if let custom = ProcessInfo.processInfo.environment["VOICE_USE_SCRIBE_URL"], let url = URL(string: custom),
           ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") { return url }
        return api
    }
    /// Keyterms per clip. 201 = a typical personal dictionary in full: on a 60-clip real-dictation bench, names wrong
    /// went from 16.3% with the top 100 to 10.9% with all 201. Over 100, Scribe bills each clip as at least 20 s.
    static let defaultKeyterms = 201
    /// The speech-to-text model: scribe_v2 unless config.json {"model"} names another in `models`.
    static let defaultModel = "scribe_v2"
    static let models: Set<String> = ["scribe_v2", "scribe_v3"]

    enum Failure: LocalizedError, Equatable {
        case unauthorized
        case quota
        case status(Int)
        case unreachable
        case noText
        var errorDescription: String? {
            switch self {
            case .unauthorized: return "ElevenLabs refused the key."
            case .quota: return "ElevenLabs: out of credits."
            case .status(let code): return "Scribe answered \(code)."
            case .unreachable: return "Scribe could not be reached."
            case .noText: return "Scribe returned no text."
            }
        }
    }
    struct Heard: Equatable, Sendable { let text: String; let language: String? }

    /// Ephemeral: no cookies, no cache, nothing on disk. Redirects are refused, so the key never follows one.
    /// 30 s of silence on the socket is a dead connection (dictation clips are seconds long).
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Opens the TLS connection ahead of the upload, while the user is still talking.
    static func warm() {
        var request = URLRequest(url: api.deletingLastPathComponent().deletingLastPathComponent())
        request.httpMethod = "HEAD"
        session.dataTask(with: request).resume()
    }

    /// One Scribe call, retried like transcribe.mjs scribe(): a request refused over its hints (400/422
    /// naming keyterms) once without them; one that never got there (connection error, 429, 503) once
    /// after `pause`. Not a timeout or another 5xx: Scribe may have done, and billed, the work.
    static func call(_ audio: Data, key: String, terms: [String], language: String? = Config.currentLanguage, model: String = Config.currentModel, to endpoint: URL = Scribe.endpoint,
                     session: URLSession = Scribe.session, pause: Duration = .seconds(2)) async throws -> Heard {
        var hints = terms
        var answer: (Data, HTTPURLResponse)?
        for attempt in 0..<3 {
            let boundary = "dictation-" + UUID().uuidString
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue(key, forHTTPHeaderField: "xi-api-key")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let response: (Data, HTTPURLResponse)
            do {
                let (data, raw) = try await session.upload(for: request, from: form(audio, terms: hints, language: language, model: model, boundary: boundary))
                guard let http = raw as? HTTPURLResponse else { throw Failure.unreachable }
                response = (data, http)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if attempt > 0 || (error as? URLError)?.code == .timedOut { throw Failure.unreachable }
                try await Task.sleep(for: pause)
                continue
            }
            let (data, http) = response
            if (200...299).contains(http.statusCode) { answer = response; break }
            let detail = String(decoding: data.prefix(4096), as: UTF8.self)
            if !hints.isEmpty, [400, 422].contains(http.statusCode), detail.range(of: "key ?term|keyword", options: [.regularExpression, .caseInsensitive]) != nil {
                hints = []; continue
            }
            if attempt == 0, [429, 503].contains(http.statusCode) { try await Task.sleep(for: pause); continue }
            // Only the status: never the key, the audio or Scribe's body. 401 carries a status word
            // (quota_exceeded, invalid_api_key, ...): the word alone tells credits from a bad key.
            if http.statusCode == 401 {
                struct Detail: Decodable { struct D: Decodable { let status: String? }; let detail: D? }
                let status = (try? JSONDecoder().decode(Detail.self, from: data))?.detail?.status
                throw status == "quota_exceeded" ? Failure.quota : Failure.unauthorized
            }
            throw Failure.status(http.statusCode)
        }
        guard let data = answer?.0 else { throw Failure.unreachable }
        struct Result: Decodable { let text: String?; let language_code: String? }
        guard let result = try? JSONDecoder().decode(Result.self, from: data), let text = result.text else { throw Failure.noText }
        return Heard(text: text.trimmingCharacters(in: .whitespacesAndNewlines), language: result.language_code)
    }

    /// The multipart body, in a fixed field order (the tests pin it).
    static func form(_ audio: Data, terms: [String], language: String? = nil, model: String = Scribe.defaultModel, boundary: String) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model_id", model)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n".utf8))
        field("tag_audio_events", "false")
        // Dictated prompts: drop "um", false starts and coughs. Language is detected.
        field("no_verbatim", "true")
        // A preferred language skips detection (short clips are sometimes detected wrong); nil = detect.
        if let language { field("language_code", language) }
        field("timestamps_granularity", "none")
        // Keyterms never hold a quote or line break (Keyterms.normalize), so they go as they are.
        for term in terms { field("keyterms", term) }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}
