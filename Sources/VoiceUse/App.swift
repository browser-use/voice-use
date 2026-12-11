import AppKit
import CoreAudio
import AVFoundation
import ServiceManagement

@main
struct Main {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--preview" { Demo.preview(Array(args.dropFirst())); return }
        if let first = args.first, first.hasPrefix("--") { CLI.run(args); return }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// Idle -> recording (Fn down, or Fn+Space) -> transcribing (Fn up, Fn+Space again, or the pill's check) -> pasted -> idle.
/// Fn held: push to talk, the release transcribes (a tap shorter than `holdSeconds` is nothing). Fn+Space: hands-free,
/// latched until Fn+Space again or the check. Only the pill's X cancels: Esc never touches a dictation (people hit Esc
/// in their editor while talking and must not lose the recording), it goes to the app in front like any other key. A new press
/// while a clip is still uploading starts recording at once; the upload finishes on its own.
@MainActor
final class Session {
    enum State: Equatable { case idle, recording(latched: Bool), transcribing }
    private(set) var state: State = .idle { didSet { onChange(state) } }
    var onChange: (State) -> Void = { _ in }
    var onResult: (Result<String, Error>, Stat) -> Void = { _, _ in }
    let recorder: AudioInput
    let pill = Pill()
    var history: History = .shared
    /// Seams for tests: the mic permission check, the config, Scribe and the paste. Production uses the real ones.
    var microphoneAuthorized: () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    var loadConfig: @Sendable () -> Config = { Config.load() }
    var transcribe: @Sendable (Data, String, [String]) async throws -> Scribe.Heard = { try await Scribe.call($0, key: $1, terms: $2) }
    var paste: (String, Bool) -> Void = { Paste.insert($0, keep: $1) }
    /// The Carbon re-check (clip, Scribe's draft, dictionary, OpenRouter key -> fixed text or nil) and the in-app swap.
    var recheck: @Sendable (URL, String, [String], String) async -> String? = { await Carbon.recheck(audio: $0, draft: $1, dictionary: $2, key: $3) }
    var replaceInApp: (String, String, NSRunningApplication?) -> Bool = { Carbon.replaceInApp(old: $0, new: $1, target: $2) }
    /// What the last dictation said, for the menu's "Copy last transcript" when a paste had nowhere to go.
    private(set) var lastText = ""
    private var lastTextAt = Date.distantPast
    private var pressedAt = Date()
    private var startMs = 0
    /// The app the user was in when the key went down: where the text goes.
    private var target: NSRunningApplication?
    /// Config, dictionary and keyterms, computed off the main thread while the user talks.
    private var prepared: Task<(Config, [String]), Never>?
    private var job: Task<Void, Never>?
    private var lastCall = Date.distantPast
    private var meter: Timer?

    init(recorder: AudioInput = Recorder()) {
        self.recorder = recorder
        pill.onCancel = { [weak self] in self?.cancel() }
        pill.onFinish = { [weak self] in self?.finish() }
    }

    var isRecording: Bool { if case .recording = state { return true } else { return false } }

    /// The input this recording comes from, kept with the transcript (to compare mics in History).
    var currentMic: () -> String? = { Microphone.current()?.name }
    private var mic: String?

    func pasteLast() {
        let text = lastText.isEmpty ? history.recent(limit: 1).first?.text ?? "" : lastText
        guard !text.isEmpty else { return }
        let config = loadConfig()
        paste(text + (config.trailingSpace ? " " : ""), config.copyToClipboard)
    }

    /// The default input changed: the next recording opens the new one (not the one prepared at idle).
    func inputChanged() { if !isRecording { recorder.reset() } }

    /// Hold Fn to talk is on (the menu toggle). Off: a lone Fn press never records.
    var holdToTalk: () -> Bool = { Config.holdToTalk }

    /// Fn went down on its own.
    func pushStart() {
        guard holdToTalk() else { return }
        switch state {
        case .idle, .transcribing: begin(latched: false)
        case .recording: break
        }
    }

    /// Fn came up after a push (no other key in between).
    func pushEnd(held: TimeInterval, holdSeconds: Double) {
        if let pushProblem { self.pushProblem = nil; if held >= holdSeconds { pushProblem() }; return }
        guard case .recording(latched: false) = state else { return }
        if held >= holdSeconds { finish() } else { cancel(quiet: true) }
    }

    /// Another key went down while Fn was held: that was a shortcut, not a dictation.
    func pushCancel() {
        pushProblem = nil
        guard case .recording(latched: false) = state else { return }
        cancel(quiet: true)
    }

    /// Fn+Space.
    func toggle() {
        switch state {
        case .idle, .transcribing: begin(latched: true)
        case .recording(latched: false): state = .recording(latched: true); pill.show(.recording(latched: true))
        case .recording(latched: true): finish()
        }
    }

    /// Why the last push could not record, told on release if it was a real hold (Fn+Delete must stay silent).
    private var pushProblem: (() -> Void)?

    private func begin(latched: Bool) {
        pressedAt = Date()
        pushProblem = nil
        guard microphoneAuthorized() else {
            let tell = { [pill] in
                pill.show(.message("Microphone blocked: System Settings", tint: .systemOrange)); pill.hide(after: 2.5)
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
            if latched { tell() } else { pushProblem = tell }
            return
        }
        guard recorder.start() else {
            let tell = { [pill] in pill.show(.message("No microphone", tint: .systemOrange)); pill.hide(after: 1.5) }
            if latched { tell() } else { pushProblem = tell }
            return
        }
        startMs = Int(Date().timeIntervalSince(pressedAt) * 1000)
        mic = currentMic()
        state = .recording(latched: latched)
        // Fn+Delete and friends would flash a pill: a push shows it only once it is clearly a dictation.
        pill.show(.recording(latched: latched), after: latched ? 0 : 0.15)
        meter?.invalidate()
        meter = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in guard let self else { return }; self.pill.level(self.recorder.level) }
        }
        // A clip still uploading is left alone: it pastes and lands in history on its own.
        let front = NSWorkspace.shared.frontmostApplication
        target = front
        let loadConfig = self.loadConfig
        prepared = Task.detached(priority: .userInitiated) {
            let config = loadConfig()
            return (config, config.keyterms(onScreen: Paste.onScreen(front)))
        }
        if Date().timeIntervalSince(lastCall) > 30 { Scribe.warm() }
    }

    /// The pill's X: drop the recording, or abandon the upload (nothing is pasted). `quiet`: no "Cancelled" flash
    /// (a short Fn tap, Fn+arrow). Not wired to Esc, on purpose: see `AppDelegate.wire`.
    func cancel(quiet: Bool = false) {
        switch state {
        case .recording: recorder.cancel()
        case .transcribing: job?.cancel()
        case .idle: return
        }
        meter?.invalidate(); meter = nil
        state = .idle
        if quiet { pill.hide() } else { pill.show(.message("Cancelled", tint: .systemGray)); pill.hide(after: 0.8) }
        recorder.prepare()
    }

    /// Fn up, Fn+Space again, or the check: stop recording and transcribe.
    func finish() {
        guard isRecording else { return }
        meter?.invalidate(); meter = nil
        guard let (url, seconds) = recorder.stop() else { state = .idle; pill.hide(); return }
        let released = Date()
        state = .transcribing
        if seconds < 0.3 {
            try? FileManager.default.removeItem(at: url)
            state = .idle; pill.hide(); recorder.prepare(); return
        }
        pill.show(.transcribing)
        let target = self.target
        let loadConfig = self.loadConfig
        let prepared = self.prepared ?? Task.detached { let c = loadConfig(); return (c, c.keyterms()) }
        let transcribe = self.transcribe
        var stat = Stat(at: ISO8601DateFormatter().string(from: released), ok: false, audioSeconds: (seconds * 100).rounded() / 100, bytes: 0,
                        keyterms: 0, startMs: startMs, scribeMs: 0, totalMs: 0, chars: 0, mic: mic)
        let mic = self.mic
        lastCall = released
        job = Task { [weak self] in
            // Only this job's state is touched: a newer recording started in the meantime is left alone.
            @MainActor func settle() { if let self, self.state == .transcribing { self.state = .idle; self.recorder.prepare() } }
            do {
                let (config, terms) = await prepared.value
                guard let key = config.apiKey else { throw Failure.noKey(config.problem) }
                let audio = try Data(contentsOf: url)
                stat.bytes = audio.count
                stat.keyterms = terms.count
                // Bounded by the clip: 15 s plus twice its length, at most 60 s. The pill's X cancels earlier.
                let heard = try await withThrowingTaskGroup(of: Scribe.Heard.self) { group in
                    group.addTask { try await transcribe(audio, key, terms) }
                    group.addTask { try await Task.sleep(for: .seconds(min(60, 15 + 2 * seconds))); throw Failure.slow }
                    let first = try await group.next()!
                    group.cancelAll()
                    return first
                }
                try Task.checkCancellation()
                stat.scribeMs = Int(Date().timeIntervalSince(released) * 1000)
                stat.language = heard.language
                stat.chars = heard.text.count
                if let self, !heard.text.isEmpty, released >= self.lastTextAt {
                    self.lastText = heard.text
                    self.lastTextAt = released
                }
                if heard.text.isEmpty {
                    try? FileManager.default.removeItem(at: url)
                    if self?.state == .transcribing { self?.pill.show(.message("Nothing heard", tint: .systemOrange)); self?.pill.hide(after: 1.2) }
                } else {
                    if let target, NSWorkspace.shared.frontmostApplication != target, !target.isTerminated {
                        target.activate()
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    self?.paste(heard.text + (config.trailingSpace ? " " : ""), config.copyToClipboard)
                    if self?.state == .transcribing { self?.pill.done() }
                    // History takes the audio file (moved, not copied) when it is kept; else it goes.
                    let history = self?.history
                    let keep = config.keepAudio
                    // Carbon re-check (off by default): a copy of the clip, taken before history moves it.
                    let recheck = config.carbonApplies(seconds: seconds) ? self?.recheck : nil
                    Task.detached(priority: .utility) {
                        var clip: URL?
                        if recheck != nil {
                            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("carbon-\(UUID().uuidString).m4a")
                            if (try? FileManager.default.copyItem(at: url, to: copy)) != nil { clip = copy }
                        }
                        let row = history?.add(text: heard.text, at: released, seconds: seconds, app: target?.localizedName, language: heard.language, audio: keep ? url : nil, mic: mic)
                        try? FileManager.default.removeItem(at: url)   // a no-op after a successful move
                        guard let recheck, let clip, let key = config.openrouterKey else { return }
                        defer { try? FileManager.default.removeItem(at: clip) }
                        guard let fixed = await recheck(clip, heard.text, Array(config.dictionary.terms.prefix(Carbon.maxTerms)), key) else { return }
                        if let row { history?.update(id: row.id, text: fixed) }
                        await self?.applyFix(draft: heard.text, fixed: fixed, released: released, target: target, config: config)
                    }
                }
                stat.totalMs = Int(Date().timeIntervalSince(released) * 1000)
                stat.ok = true
                stat.append()
                settle()
                self?.onResult(.success(heard.text), stat)
            } catch {
                try? FileManager.default.removeItem(at: url)
                stat.totalMs = Int(Date().timeIntervalSince(released) * 1000)
                if error is CancellationError { stat.error = "cancelled"; stat.append(); return }
                stat.error = error.localizedDescription
                stat.append()
                if self?.state == .transcribing { self?.pill.show(.message(error.localizedDescription, tint: .systemOrange)); self?.pill.hide(after: 2.5) }
                settle()
                self?.onResult(.failure(error), stat)
            }
        }
    }

    /// Carbon's fix, after the paste: the last transcript, the clipboard (only while it still holds the draft), and
    /// the app (only where Carbon.replaceInApp finds the draft safely).
    func applyFix(draft: String, fixed: String, released: Date, target: NSRunningApplication?, config: Config) {
        if released == lastTextAt { lastText = fixed }
        let space = config.trailingSpace ? " " : ""
        if config.copyToClipboard, NSPasteboard.general.string(forType: .string) == draft + space { Paste.copy(fixed + space) }
        _ = replaceInApp(draft, fixed, target)
    }

    enum Failure: LocalizedError {
        case noKey(String?)
        case slow
        var errorDescription: String? {
            switch self {
            case .noKey(let problem): return problem ?? "No ElevenLabs key: add it to ~/.config/voice-use/config.json"
            case .slow: return "Scribe took too long."
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let session = Session()
    private let hotkey = Hotkey()
    private let stateItem = NSMenuItem()
    private let lastItem = NSMenuItem()
    private let keyItem = NSMenuItem()
    private let dictionaryItem = NSMenuItem()
    private let historyItem = NSMenuItem(title: "History", action: #selector(openHistory), keyEquivalent: "")
    private let searchItem = NSMenuItem(title: "Search history", action: #selector(quickSearch), keyEquivalent: " ")
    private let copyItem = NSMenuItem(title: "Copy last transcript", action: #selector(copyLast), keyEquivalent: "")
    /// The last transcript's text and a button to hear its recording: what Scribe heard vs what it wrote.
    private let heardItem = NSMenuItem()
    private let playItem = NSMenuItem(title: "Play last recording", action: #selector(playLast), keyEquivalent: "p")
    private let player = AudioPlayer()
    private let audioItem = NSMenuItem(title: "Keep audio for playback", action: #selector(toggleAudio), keyEquivalent: "")
    private let holdItem = NSMenuItem(title: "Hold Fn to talk", action: #selector(toggleHold), keyEquivalent: "")
    private let languageItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
    static let languages: [(code: String, name: String)] = [("auto", "Detect automatically"), ("en", "English"), ("de", "German"), ("sl", "Slovenian"), ("es", "Spanish"), ("fr", "French"), ("it", "Italian"), ("pt", "Portuguese"), ("zh", "Chinese"), ("ja", "Japanese")]
    private let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
    private let styleItem = NSMenuItem(title: "Pill style", action: nil, keyEquivalent: "")
    private let clearItem = NSMenuItem(title: "Clear history", action: #selector(clearHistory), keyEquivalent: "")
    private let accessibilityItem = NSMenuItem(title: "Allow Accessibility (for Fn and paste)", action: #selector(accessibility), keyEquivalent: "")
    private let microphoneItem = NSMenuItem(title: "Allow Microphone", action: #selector(microphone), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
    private let fnItem = NSMenuItem(title: "Fn alone opens the emoji picker: make it do nothing", action: #selector(fixFn), keyEquivalent: "")
    private var timer: Timer?

    /// Keys to actions. Esc has one job: close the quick search when it is open (then it is eaten, as in any
    /// Spotlight-like panel). Otherwise it is not ours: it passes through, and it never ends or cancels a dictation,
    /// recording or uploading, held or hands-free. Esc gets pressed in editors all day, also while talking,
    /// and must never throw a recording away. Only the pill's X cancels (`Session.cancel` via `pill.onCancel`).
    static func wire(_ hotkey: Hotkey, to session: Session, panel: QuickPanel, holdSeconds: @escaping () -> Double = { Config.load().holdSeconds }) {
        hotkey.onPushStart = { session.pushStart() }
        hotkey.onPushEnd = { held in session.pushEnd(held: held, holdSeconds: holdSeconds()) }
        hotkey.onPushCancel = { session.pushCancel() }
        hotkey.onToggle = { session.toggle() }
        hotkey.onQuickSearch = { panel.toggle() }
        hotkey.onPasteLast = { session.pasteLast() }
        hotkey.swallowEscape = { panel.isVisible }
        hotkey.onEscape = { panel.close() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        stateItem.isEnabled = false
        lastItem.isEnabled = false
        let help = NSMenuItem(title: "Hold Fn: talk, release to paste. Fn+Space: hands-free. X on the pill: cancel.", action: nil, keyEquivalent: "")
        help.isEnabled = false
        for (entry, action) in [(keyItem, #selector(openConfig)), (dictionaryItem, #selector(openConfig))] { entry.action = action; entry.target = self }
        for entry in [historyItem, searchItem, copyItem, playItem, audioItem, holdItem, clearItem, accessibilityItem, microphoneItem, loginItem, fnItem] { entry.target = self }
        searchItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(stateItem)
        menu.addItem(help)
        menu.addItem(lastItem)
        menu.addItem(.separator())
        heardItem.isEnabled = false
        menu.addItem(heardItem)
        menu.addItem(playItem)
        menu.addItem(historyItem)
        menu.addItem(searchItem)
        menu.addItem(copyItem)
        menu.addItem(audioItem)
        menu.addItem(holdItem)
        languageItem.submenu = NSMenu()
        menu.addItem(languageItem)
        menu.addItem(clearItem)
        menu.addItem(.separator())
        menu.addItem(keyItem)
        menu.addItem(dictionaryItem)
        menu.addItem(.separator())
        micItem.submenu = NSMenu()
        menu.addItem(micItem)
        styleItem.submenu = NSMenu()
        for style in PillStyle.allCases {
            let entry = NSMenuItem(title: style.displayName, action: #selector(selectStyle(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = style.rawValue
            styleItem.submenu?.addItem(entry)
        }
        menu.addItem(styleItem)
        session.pill.style = PillStyle.saved
        menu.addItem(.separator())
        menu.addItem(accessibilityItem)
        menu.addItem(microphoneItem)
        menu.addItem(fnItem)
        menu.addItem(loginItem)
        menu.addItem(withTitle: "Open latency log", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Voice Use", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        item.menu = menu

        session.onChange = { [weak self] state in
            // Never play into the mic: a new recording stops playback.
            if case .recording = state { self?.player.stop() }
            self?.render(state)
        }
        session.onResult = { [weak self] result, stat in
            switch result {
            case .success: self?.lastItem.title = String(format: "Last: %.2f s to text, %.2f s total, %d chars, %d keyterms", Double(stat.scribeMs) / 1000, Double(stat.totalMs) / 1000, stat.chars, stat.keyterms) + (stat.mic.map { " · " + $0 } ?? "")
            case .failure(let error): self?.lastItem.title = "Last: " + error.localizedDescription
            }
        }
        Microphone.watch { [weak self] in
            guard let self else { return }
            self.session.inputChanged()
            self.render(self.session.state)
        }
        Self.wire(hotkey, to: session, panel: QuickPanel.shared)
        QuickPanel.shared.onVisibilityChange = { [weak self] in self?.render(self?.session.state ?? .idle) }
        QuickPanel.shared.onPaste = { transcript in Self.paste(transcript) }
        HistoryWindow.shared.onPaste = { transcript in Self.paste(transcript) }
        Recorder.sweep()
        render(.idle)

        Task { [weak self] in
            if await Recorder.microphoneAccess() { self?.session.recorder.prepare() }
            if !Hotkey.trusted { Hotkey.askForTrust() }
            self?.tick()
            // Accessibility can come and go after launch (granted later, revoked, re-granted): keep the tap honest.
            self?.timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        }
    }

    /// A past transcript into whatever is in front now (the panel/window has already handed focus back).
    static func paste(_ transcript: Transcript) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            Paste.insert(transcript.text, keep: Config.load().copyToClipboard)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.recorder.cancel()
        hotkey.stop()
    }

    private func tick() {
        if !Hotkey.trusted { hotkey.stop() } else if !hotkey.isLive { hotkey.start() }
        render(session.state)
    }

    private var armed: Bool { Hotkey.trusted && hotkey.isLive }

    private func render(_ state: Session.State) {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let symbol: String
        var red = false
        let name: String
        switch state {
        case .idle:
            name = "idle"
            if !armed { symbol = "mic.slash"; stateItem.title = "Waiting for Accessibility permission" }
            else if !mic { symbol = "mic.slash"; stateItem.title = "Waiting for Microphone permission" }
            else if Hotkey.secureInput { symbol = "mic.slash"; stateItem.title = "Paused: a secure field (password, Terminal secure input) has the keyboard" }
            else { symbol = "mic"; stateItem.title = "Ready" }
        case .recording(let latched):
            name = latched ? "recording-latched" : "recording"
            symbol = "mic.fill"; red = true; stateItem.title = latched ? "Listening (Fn+Space again to stop)" : "Listening (release Fn to stop)"
        case .transcribing: name = "transcribing"; symbol = "ellipsis.circle"; stateItem.title = "Transcribing (X on the pill cancels)"
        }
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Voice Use")
        if red { image = image?.withSymbolConfiguration(.init(paletteColors: [.systemRed])); image?.isTemplate = false } else { image?.isTemplate = true }
        item.button?.image = image
        accessibilityItem.isHidden = armed
        microphoneItem.isHidden = mic
        fnItem.isHidden = FnKey.doesNothing
        copyItem.isHidden = session.lastText.isEmpty
        Status.write(state: name, armed: armed, quickPanel: QuickPanel.shared.isVisible)
    }

    @objc private func accessibility() {
        Hotkey.askForTrust()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func microphone() {
        Task { if !(await Recorder.microphoneAccess()) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) } }
    }
    @objc private func copyLast() { Paste.copy(session.lastText) }
    @objc private func playLast() {
        guard let last = session.history.recent(limit: 1).first else { return }
        player.toggle(last)
    }
    @objc private func fixFn() { FnKey.makeItDoNothing(); render(session.state) }
    @objc private func openHistory() { HistoryWindow.shared.show() }
    @objc private func quickSearch() { QuickPanel.shared.toggle() }
    @objc private func toggleAudio() { UserDefaults.standard.set(!Config().keepAudio, forKey: "keepAudio") }
    @objc private func toggleBluetoothAudio() {
        Microphone.preserveBluetoothAudio.toggle()
        session.inputChanged()
    }
    @objc private func selectMic(_ sender: NSMenuItem) {
        Microphone.select(AudioDeviceID(sender.tag))
        session.inputChanged()
    }
    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let style = (sender.representedObject as? String).flatMap(PillStyle.init(rawValue:)) else { return }
        PillStyle.saved = style
        session.pill.style = style
    }
    @objc private func selectLanguage(_ sender: NSMenuItem) { UserDefaults.standard.set(sender.representedObject as? String ?? "auto", forKey: "language") }
    @objc private func toggleHold() { UserDefaults.standard.set(!Config.holdToTalk, forKey: "holdToTalk") }
    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear history?"
        alert.informativeText = "Every saved transcript and recording on this Mac goes away. The clipboard is not touched."
        alert.addButton(withTitle: "Clear").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { session.history.clear() }
        previous?.activate(options: [])
    }
    @objc private func openConfig() {
        try? FileManager.default.createDirectory(at: Config.own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.activateFileViewerSelecting([Config.ownFile])
    }
    @objc private func openLog() { NSWorkspace.shared.open(Stat.file) }
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch {
            session.pill.show(.message("Start at login: " + error.localizedDescription, tint: .systemOrange)); session.pill.hide(after: 3)
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        let config = Config.load()
        keyItem.title = config.problem ?? (config.apiKey == nil ? "No ElevenLabs key: add it to ~/.config/voice-use/config.json" : "Key: " + config.keySource!)
        dictionaryItem.title = config.dictionaryFile == nil ? "No dictionary (optional): ~/.config/voice-use/vocabulary.json" : "Dictionary: \(config.dictionary.count) terms, \(config.keyterms) per recording"
        let n = session.history.count
        historyItem.title = n == 0 ? "History (empty)" : "History (\(n))"
        audioItem.state = config.keepAudio ? .on : .off
        holdItem.state = Config.holdToTalk ? .on : .off
        let language = Config.currentLanguage ?? "auto"
        languageItem.title = "Language: " + (Self.languages.first { $0.code == language }?.name ?? language)
        languageItem.submenu?.removeAllItems()
        for entry in Self.languages {
            let item = NSMenuItem(title: entry.name, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.code
            item.state = entry.code == language ? .on : .off
            languageItem.submenu?.addItem(item)
        }
        let last = session.history.recent(limit: 1).first
        heardItem.isHidden = last == nil
        playItem.isHidden = last == nil
        if let last {
            let text = last.text.count > 80 ? String(last.text.prefix(80)) + "…" : last.text
            heardItem.title = "“" + text + "”"
            heardItem.toolTip = last.text
            let length = String(format: "%.0f s", last.seconds)
            if last.audio == nil {
                playItem.title = "Play last recording (audio not kept)"; playItem.action = nil
            } else {
                playItem.action = #selector(playLast)
                playItem.title = player.playing == last.id ? "Stop playback" : "Play last recording (\(length)" + (last.mic.map { ", " + $0 } ?? "") + ")"
            }
        }
        let current = Microphone.current()
        micItem.title = "Microphone: " + (current?.name ?? "none")
        micItem.submenu?.removeAllItems()
        let preserve = NSMenuItem(title: "Preserve Bluetooth audio", action: #selector(toggleBluetoothAudio), keyEquivalent: "")
        preserve.target = self
        preserve.state = Microphone.preserveBluetoothAudio ? .on : .off
        preserve.toolTip = "Use a separate microphone to keep Bluetooth headphones in music mode. This changes the system input. Disable this option, then select your headset microphone to use it."
        micItem.submenu?.addItem(preserve)
        micItem.submenu?.addItem(.separator())
        for input in Microphone.inputs() {
            let entry = NSMenuItem(title: input.name, action: #selector(selectMic(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = Int(input.id)
            entry.state = input.id == current?.id ? .on : .off
            micItem.submenu?.addItem(entry)
        }
        for entry in styleItem.submenu?.items ?? [] { entry.state = entry.representedObject as? String == PillStyle.saved.rawValue ? .on : .off }
        clearItem.isHidden = n == 0
        switch SMAppService.mainApp.status {
        case .enabled: loginItem.state = .on; loginItem.title = "Start at login"
        case .requiresApproval: loginItem.state = .mixed; loginItem.title = "Start at login (approve in System Settings)"
        default: loginItem.state = .off; loginItem.title = "Start at login"
        }
        tick()
    }
}

/// `VoiceUse --check | --status | --transcribe f.m4a | --record N out.m4a | --paste "text" | --dictate N | --press ... | --import-wispr | --demo DIR`:
/// the same code without the hotkey, for tests and latency numbers from a shell.
enum CLI {
    static func run(_ args: [String]) {
        let out = FileHandle.standardOutput
        func print(_ object: Any) {
            let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            out.write(data + Data("\n".utf8))
        }
        var done = false
        var status: Int32 = 0
        Task { @MainActor in
            defer { done = true }
            let config = Config.load()
            switch args[0] {
            case "--check":
                print(["key": config.keySource ?? "none", "problem": config.problem ?? "", "keyterms": config.keyterms, "model": config.model, "dictionary": config.dictionaryFile?.path ?? "none",
                       "terms": config.dictionary.count, "accessibility": Hotkey.trusted, "secure_input": Hotkey.secureInput,
                       "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "endpoint": Scribe.endpoint.absoluteString,
                       "history": History.shared.count, "sample": Array(config.keyterms().prefix(12))])
            case "--status":
                // What the running app sees (its own grants), not this shell's.
                if let s = Status.read() { print(s) } else { print(["error": "no status.json: is the app running?"]); status = 1 }
            case "--transcribe" where args.count > 1:
                guard let key = config.apiKey, let audio = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else { print(["error": config.problem ?? "no key or no file"]); status = 1; return }
                let terms = config.keyterms()
                let t0 = Date()
                do {
                    let heard = try await Scribe.call(audio, key: key, terms: terms)
                    print(["text": heard.text, "language": heard.language ?? "", "scribe_ms": Int(Date().timeIntervalSince(t0) * 1000), "bytes": audio.count, "keyterms": terms.count])
                } catch { print(["error": error.localizedDescription, "scribe_ms": Int(Date().timeIntervalSince(t0) * 1000)]); status = 1 }
            case "--record" where args.count > 2:
                guard await Recorder.microphoneAccess() else { print(["error": "no microphone permission"]); status = 1; return }
                let recorder = Recorder()
                recorder.prepare()
                let t0 = Date()
                recorder.start()
                let startMs = Int(Date().timeIntervalSince(t0) * 1000)
                var levels: [Float] = []
                for _ in 0..<Int((Double(args[1]) ?? 3) * 10) { try? await Task.sleep(for: .milliseconds(100)); levels.append(recorder.level) }
                guard let (url, seconds) = recorder.stop() else { print(["error": "recorder"]); status = 1; return }
                try? FileManager.default.moveItem(at: url, to: URL(fileURLWithPath: args[2]))
                print(["file": args[2], "seconds": seconds, "start_ms": startMs, "peak_level": levels.max() ?? 0])
            case "--paste" where args.count > 1:
                try? await Task.sleep(for: .seconds(Double(args.count > 2 ? args[2] : "") ?? 0))
                Paste.insert(args[1])
                try? await Task.sleep(for: .seconds(1.5))
                print(["pasted": args[1].count, "accessibility": Hotkey.trusted])
            case "--dictate" where args.count > 1:
                // The whole pipeline, timed like the app: record N s, Scribe, paste into the front app.
                guard await Recorder.microphoneAccess(), let key = config.apiKey else { print(["error": config.problem ?? "microphone or key"]); status = 1; return }
                let recorder = Recorder()
                recorder.prepare()
                let front = NSWorkspace.shared.frontmostApplication
                let t0 = Date()
                recorder.start()
                let startMs = Int(Date().timeIntervalSince(t0) * 1000)
                Scribe.warm()
                let terms = config.keyterms(onScreen: Paste.onScreen(front))
                try? await Task.sleep(for: .seconds(Double(args[1]) ?? 3))
                guard let (url, seconds) = recorder.stop() else { print(["error": "recorder"]); status = 1; return }
                let released = Date()
                let audio = (try? Data(contentsOf: url)) ?? Data()
                try? FileManager.default.removeItem(at: url)
                do {
                    let heard = try await Scribe.call(audio, key: key, terms: terms)
                    let scribeMs = Int(Date().timeIntervalSince(released) * 1000)
                    Paste.insert(heard.text + (config.trailingSpace ? " " : ""), keep: config.copyToClipboard)
                    let totalMs = Int(Date().timeIntervalSince(released) * 1000)
                    try? await Task.sleep(for: .seconds(1.5))
                    print(["text": heard.text, "audio_s": seconds, "bytes": audio.count, "keyterms": terms.count, "start_ms": startMs, "scribe_ms": scribeMs, "total_ms": totalMs])
                } catch { print(["error": error.localizedDescription]); status = 1 }
            case "--press" where args.count > 1:
                // Synthetic keys into the running app's tap (needs the app armed): fn SECONDS | toggle | esc | quick.
                switch args[1] {
                case "fn":
                    Hotkey.Synthetic.fn(down: true)
                    try? await Task.sleep(for: .seconds(Double(args.count > 2 ? args[2] : "") ?? 2))
                    Hotkey.Synthetic.fn(down: false)
                case "toggle":
                    Hotkey.Synthetic.fn(down: true); try? await Task.sleep(for: .milliseconds(40))
                    Hotkey.Synthetic.key(Hotkey.space, down: true, fn: true); try? await Task.sleep(for: .milliseconds(60))
                    Hotkey.Synthetic.key(Hotkey.space, down: false, fn: true); try? await Task.sleep(for: .milliseconds(40))
                    Hotkey.Synthetic.fn(down: false)
                case "esc":
                    Hotkey.Synthetic.key(Hotkey.escape, down: true); try? await Task.sleep(for: .milliseconds(50)); Hotkey.Synthetic.key(Hotkey.escape, down: false)
                case "quick":
                    Hotkey.Synthetic.key(Hotkey.space, down: true, flags: [.maskControl, .maskAlternate]); try? await Task.sleep(for: .milliseconds(50))
                    Hotkey.Synthetic.key(Hotkey.space, down: false, flags: [.maskControl, .maskAlternate])
                default: print(["error": "press what? fn SECONDS | toggle | esc | quick"]); status = 2; return
                }
                try? await Task.sleep(for: .milliseconds(300))
                print(["pressed": args[1], "app": Status.read() ?? [:]])
            case "--import-wispr":
                // Wispr Flow's past dictations into history, once; the installer runs it when Wispr's database is there.
                do {
                    let db = args.count > 1 ? URL(fileURLWithPath: args[1]) : WisprImport.defaultDatabase
                    let o = try WisprImport.run(db, into: History.shared)
                    print(["found": o.found, "imported": o.imported, "skipped": o.skipped, "history": History.shared.count])
                } catch { print(["error": error.localizedDescription]); status = 1 }
            case "--demo" where args.count > 1:
                // Every pill style through a dictation, the history window and the quick panel, as PNGs/GIFs.
                status = Demo.run(Array(args.dropFirst())) ? 0 : 1
            default:
                out.write(Data("usage: VoiceUse [--check | --status | --transcribe file.m4a | --record SECONDS out.m4a | --paste TEXT [DELAY] | --dictate SECONDS | --press fn SECONDS|toggle|esc|quick | --import-wispr [flow.sqlite] | --demo DIR [--levels file.txt] [--style name|all] | --preview SECONDS [style] [frost]]\n".utf8))
                status = 2
            }
        }
        // Pump the main run loop: the work runs on the main actor, and Paste restores the pasteboard from it.
        while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05)) }
        exit(status)
    }
}
