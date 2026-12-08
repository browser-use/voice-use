import AppKit
import AVFoundation
import SwiftUI

/// Wispr Flow's history window: search on top, transcripts grouped by day (TODAY, YESTERDAY, then dates), each
/// row with the time, the text, and Paste, Copy, Play (when audio was kept) and Delete on hover. Opened from the
/// menu bar; one window, hidden on close and reused.
@MainActor
final class HistoryWindow {
    static let shared = HistoryWindow()
    var history: History = .shared
    /// Called when the user picks "Paste" on a row: the window closes, the caller pastes into the front app.
    var onPaste: (Transcript) -> Void = { _ in }

    private var window: NSWindow?
    private var model: HistoryModel?
    /// The app that was in front when the window opened: focus goes back to it on close, so Paste lands there.
    private var previous: NSRunningApplication?
    private var closing: NSObjectProtocol?

    init() {}

    func show() {
        if window == nil { makeWindow() }
        if let front = NSWorkspace.shared.frontmostApplication, front != .current { previous = front }
        model?.reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        guard let window, window.isVisible else { return }
        window.orderOut(nil)
        handBack()
    }

    /// Red button, Cmd+W or close(): playback stops and the previous app is front again.
    private func handBack() {
        model?.player.stop()
        if let previous, !previous.isTerminated { previous.activate(options: []) } else { NSApp.hide(nil) }
    }

    private func makeWindow() {
        let model = HistoryModel(load: { [history] in history.search($0, limit: 500) })
        model.onPaste = { [weak self] t in self?.close(); self?.onPaste(t) }
        model.onDelete = { [history] in history.delete(id: $0) }
        self.model = model
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 660),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "History"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.minSize = NSSize(width: 420, height: 480)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: HistoryView(model: model, topInset: 30))
        w.setFrameAutosaveName("HistoryWindow")
        if !w.setFrameUsingName("HistoryWindow") { w.center() }
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handBack() }
        }
        window = w
    }

    /// The window's content drawn to an image at a fixed size, with `transcripts` instead of the database (demo renderer).
    func snapshot(_ transcripts: [Transcript], size: NSSize = NSSize(width: 520, height: 640)) -> NSImage? {
        snapshot(transcripts, size: size, dark: NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    func snapshot(_ transcripts: [Transcript], size: NSSize, dark: Bool) -> NSImage? {
        let model = HistoryModel(load: { q in
            let tokens = History.tokens(q)
            return tokens.isEmpty ? transcripts : transcripts.filter { History.score(tokens: tokens, text: $0.text, app: $0.app) > 0 }
        })
        model.reloadNow()
        let view = HistoryView(model: model, topInset: 0, still: true)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(size)
        var image: NSImage?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { image = renderer.nsImage }
        return image
    }
}

// MARK: - Model

/// What the view shows. `load` is the data source: the store (filtered by History.search) or a fixed list (demo).
@MainActor
final class HistoryModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { reload() } } }
    @Published private(set) var sections: [DaySection] = []
    @Published var expanded: Set<Int64> = []
    @Published var copied: Int64?
    let player = AudioPlayer()
    var onPaste: (Transcript) -> Void = { _ in }
    var onDelete: (Int64) -> Void = { _ in }
    private let load: (String) -> [Transcript]
    private var observer: NSObjectProtocol?
    private var generation = 0

    init(load: @escaping (String) -> [Transcript]) {
        self.load = load
        observer = NotificationCenter.default.addObserver(forName: History.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// Off the main thread: the store is synchronous and a search over thousands of rows should not stall typing.
    func reload() {
        generation += 1
        let g = generation, q = query, load = load
        Task.detached(priority: .userInitiated) {
            let rows = load(q)
            await MainActor.run { [weak self] in
                guard let self, self.generation == g else { return }
                self.sections = DaySection.group(rows)
            }
        }
    }

    func reloadNow() { sections = DaySection.group(load(query)) }

    func copy(_ t: Transcript) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t.text, forType: .string)
        copied = t.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.copied == t.id { self?.copied = nil }
        }
    }

    func delete(_ t: Transcript) {
        if player.playing == t.id { player.stop() }
        onDelete(t.id)
    }

    func toggle(_ t: Transcript) {
        if expanded.contains(t.id) { expanded.remove(t.id) } else { expanded.insert(t.id) }
    }
}

/// Transcripts of one calendar day, newest first, titled TODAY, YESTERDAY, then "Tue, Nov 11" (year added when not this year).
struct DaySection: Identifiable {
    let day: Date
    let title: String
    let rows: [Transcript]
    var id: Date { day }

    static func group(_ rows: [Transcript], now: Date = Date(), calendar: Calendar = .current) -> [DaySection] {
        var order: [Date] = []
        var byDay: [Date: [Transcript]] = [:]
        for t in rows.sorted(by: { $0.at != $1.at ? $0.at > $1.at : $0.id > $1.id }) {
            let day = calendar.startOfDay(for: t.at)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(t)
        }
        return order.map { DaySection(day: $0, title: title(for: $0, now: now, calendar: calendar), rows: byDay[$0] ?? []) }
    }

    static func title(for day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "TODAY" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: y) { return "YESTERDAY" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = calendar.isDate(day, equalTo: now, toGranularity: .year) ? "EEE, MMM d" : "EEE, MMM d, yyyy"
        return f.string(from: day).uppercased()
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    /// "Slack · Wireless Mic Rx · 7 s"; app and mic only when known.
    static func caption(_ t: Transcript) -> String {
        let length = t.seconds >= 60 ? String(format: "%d:%02d", Int(t.seconds) / 60, Int(t.seconds) % 60) : "\(Int(t.seconds.rounded())) s"
        return [t.app, t.mic, length].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One clip at a time; `playing` is the transcript whose audio is going.
@MainActor
final class AudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing: Int64?
    private var player: AVAudioPlayer?

    func toggle(_ t: Transcript) {
        if playing == t.id { stop(); return }
        stop()
        guard let url = t.audio, let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.delegate = self
        player = p
        playing = t.id
        p.play()
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

// MARK: - Views

struct HistoryView: View {
    @ObservedObject var model: HistoryModel
    /// Room for the traffic lights when the content runs under a transparent title bar.
    var topInset: CGFloat
    /// ImageRenderer cannot draw NSScrollView/NSTextField-backed views: a still uses a plain stack and a fake field.
    var still = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.sections.isEmpty {
                empty
            } else if still {
                // An overlay keeps the proposed size however tall the rows are; a frame would grow with them.
                Color.clear.overlay(alignment: .top) { rows }.clipped()
            } else {
                ScrollView { rows }
            }
        }
        .frame(minWidth: 420, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if !still { model.reload() } }
    }

    private var rows: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(model.sections) { section in
                Text(section.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
                ForEach(Array(section.rows.enumerated()), id: \.element.id) { i, t in
                    TranscriptRow(transcript: t, model: model)
                    if i < section.rows.count - 1 { Divider().padding(.leading, 84) }
                }
            }
        }
        .padding(.bottom, 16)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("History").font(.title2.weight(.semibold))
            SearchField(text: $model.query, still: still)
        }
        .padding(.horizontal, 20)
        .padding(.top, topInset + 14)
        .padding(.bottom, 14)
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: model.query.isEmpty ? "mic" : "magnifyingglass")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text(model.query.isEmpty ? "Hold Fn and talk. Every transcript lands here." : "No transcript matches \u{201C}\(model.query)\u{201D}.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}

/// Magnifying glass, placeholder, clear button; the rounded gray field Wispr and Spotlight use.
struct SearchField: View {
    @Binding var text: String
    var still = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            if still {
                Text(text.isEmpty ? "Search transcripts" : text)
                    .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Search transcripts", text: $text)
                    .textFieldStyle(.plain)
                    .font(.body)
            }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .quaternarySystemFill)))
    }
}

struct TranscriptRow: View {
    let transcript: Transcript
    @ObservedObject var model: HistoryModel
    @ObservedObject private var player: AudioPlayer
    @State private var hovered = false
    @State private var trashHovered = false

    init(transcript: Transcript, model: HistoryModel) {
        self.transcript = transcript
        self.model = model
        self.player = model.player
    }

    private var expanded: Bool { model.expanded.contains(transcript.id) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(DaySection.time(transcript.at))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                Text(transcript.text)
                    .font(.body)
                    .lineLimit(expanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Text(DaySection.caption(transcript))
                    if model.copied == transcript.id {
                        Text("Copied").foregroundStyle(.green).transition(.opacity)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if hovered || player.playing == transcript.id {
                actions.padding(.leading, 12)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovered ? Color.primary.opacity(0.04) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { model.toggle(transcript) } }
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private var actions: some View {
        HStack(spacing: 2) {
            icon("arrow.turn.down.left", "Paste") { model.onPaste(transcript) }
            icon("doc.on.doc", "Copy") { model.copy(transcript) }
            if transcript.audio != nil {
                let on = player.playing == transcript.id
                icon(on ? "stop.fill" : "play.fill", on ? "Stop" : "Play") { player.toggle(transcript) }
            }
            icon("trash", "Delete", tint: trashHovered ? .red : nil) { model.delete(transcript) }
                .onHover { trashHovered = $0 }
        }
        .padding(.top, 1)
    }

    private func icon(_ name: String, _ help: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint ?? .secondary)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
