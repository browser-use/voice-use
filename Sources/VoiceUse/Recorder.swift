import AVFoundation

/// What Session needs from a microphone, so tests can run the whole flow with a fake one.
protocol AudioInput: AnyObject {
    func prepare()
    @discardableResult func start() -> Bool
    func stop() -> (url: URL, seconds: Double)?
    func cancel()
    /// Drops the prepared (idle) recorder so the next one opens the current default input.
    func reset()
    var level: Float { get }
    var isRecording: Bool { get }
}

/// The microphone to one m4a (AAC, mono, 48 kHz, 128 kbps: ~16 KB per second).
/// `prepare()` opens the hardware ahead of time, so the first word after Fn is not lost.
final class Recorder: AudioInput {
    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000,
    ]
    private var recorder: AVAudioRecorder?
    private(set) var file: URL?

    static func newFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dictation-\(UUID().uuidString).m4a")
    }

    /// Allocates the recorder and the input device without recording. Called at idle.
    func prepare() {
        guard recorder == nil else { return }
        Microphone.prepareForRecording()
        let url = Self.newFile()
        guard let r = try? AVAudioRecorder(url: url, settings: Self.settings) else { return }
        r.isMeteringEnabled = true
        r.prepareToRecord()
        recorder = r
        file = url
    }

    @discardableResult
    func start() -> Bool {
        prepare()
        if recorder?.record() == true { return true }
        // A stale recorder (input device went away while idle): once more with a fresh one.
        recorder = nil; file = nil
        prepare()
        return recorder?.record() ?? false
    }

    var isRecording: Bool { recorder?.isRecording ?? false }

    /// How loud the last few milliseconds were, 0 (silence) to 1, for the pill's dots. Speech sits around 0.3-0.8.
    var level: Float {
        guard let r = recorder, r.isRecording else { return 0 }
        r.updateMeters()
        let db = r.averagePower(forChannel: 0)   // -160 (silence) ... 0 (full scale)
        return max(0, min(1, (db + 50) / 50))
    }

    /// Stops and returns the file and the seconds recorded.
    func stop() -> (url: URL, seconds: Double)? {
        guard let r = recorder, let url = file else { return nil }
        let seconds = r.currentTime
        r.stop()
        recorder = nil
        file = nil
        return (url, seconds)
    }

    func reset() {
        guard recorder?.isRecording != true else { return }
        recorder?.deleteRecording()
        recorder = nil
        file = nil
        prepare()
    }

    func cancel() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        file = nil
    }

    /// Clips left by a crash or a kill (the app deletes its own after each call).
    static func sweep() {
        let dir = FileManager.default.temporaryDirectory
        for file in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent.hasPrefix("dictation-") && file.pathExtension == "m4a" { try? FileManager.default.removeItem(at: file) }
    }

    static func microphoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}
