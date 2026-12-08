import AppKit
import Observation
import SwiftUI

/// Raycast-style quick search over history (Ctrl+Opt+Space): a floating panel in the upper middle of the screen
/// with a search field and the best matches below. Enter pastes the selected transcript into the app that was in
/// front before the panel opened; Cmd+Enter or Cmd+C copies it; Esc closes. Typing filters as you go.
///
/// The panel is a non-activating key panel: it takes keystrokes without making Voice Use the active app, so the
/// previous app is still in front when Enter pastes. The field is an NSTextField (focus is one makeFirstResponder,
/// no SwiftUI focus timing); rows and footer are SwiftUI, shared with `snapshot` so the PNG is the real view.
@MainActor
final class QuickPanel: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let shared = QuickPanel()
    var history: History = .shared
    /// The panel has closed and the previous app is front again: paste this.
    var onPaste: (Transcript) -> Void = { _ in }

    nonisolated static let width: CGFloat = 620
    nonisolated static let fieldHeight: CGFloat = 56
    nonisolated static let rowHeight: CGFloat = 44
    nonisolated static let footerHeight: CGFloat = 28
    nonisolated static let limit = 8

    let model = QuickModel()
    private let panel: Panel
    private let field = Field()
    private var previous: NSRunningApplication?

    override init() {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.height(rows: 0)), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .floating
        panel.isMovableByWindowBackground = false
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .utilityWindow
        panel.delegate = self
        panel.onCommand = { [weak self] event in self?.command(event) ?? false }

        let backdrop = Backdrop(frame: panel.contentRect(forFrameRect: panel.frame))
        panel.contentView = backdrop
        let hosting = NSHostingView(rootView: LiveBody(model: model))
        hosting.frame = backdrop.bounds
        hosting.autoresizingMask = [.width, .height]
        backdrop.addSubview(hosting)

        let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")!)
        glass.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        glass.contentTintColor = .secondaryLabelColor
        glass.frame = NSRect(x: 18, y: backdrop.bounds.height - Self.fieldHeight + 17, width: 22, height: 22)
        glass.autoresizingMask = [.minYMargin]
        backdrop.addSubview(glass)

        field.frame = NSRect(x: 50, y: backdrop.bounds.height - Self.fieldHeight + 14, width: Self.width - 50 - 18, height: 28)
        field.autoresizingMask = [.width, .minYMargin]
        field.delegate = self
        backdrop.addSubview(field)

        model.pick = { [weak self] i in self?.paste(at: i) }
    }

    var isVisible: Bool { panel.isVisible }
    /// After show() and close(): the app refreshes status.json.
    var onVisibilityChange: () -> Void = {}

    func toggle() { isVisible ? close() : show() }

    func show() {
        previous = NSWorkspace.shared.frontmostApplication
        field.stringValue = ""
        refresh(animate: false)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        onVisibilityChange()
    }

    func close() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        field.stringValue = ""
        model.query = ""
        onVisibilityChange()
    }

    // MARK: Results

    private func refresh(animate: Bool = true) {
        model.query = field.stringValue
        let q = model.query.trimmingCharacters(in: .whitespaces)
        model.results = q.isEmpty ? history.recent(limit: Self.limit) : history.search(q, limit: Self.limit)
        model.selected = 0
        place(animate: animate)
    }

    /// Centered on the main screen, top edge about 28 % down; the top edge stays put while the height follows the rows.
    private func place(animate: Bool) {
        // The screen under the mouse (where the user is working), not where the panel last was.
        let mouse = NSEvent.mouseLocation
        let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let height = Self.height(rows: model.results.count)
        let top = screen.maxY - screen.height * 0.28
        let frame = NSRect(x: (screen.midX - Self.width / 2).rounded(), y: (top - height).rounded(), width: Self.width, height: height)
        if animate && panel.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    private func move(_ delta: Int) {
        model.selected = Self.wrap(model.selected, by: delta, count: model.results.count)
    }

    private func paste(at i: Int) {
        guard model.results.indices.contains(i) else { return }
        let transcript = model.results[i]
        let previous = self.previous
        close()
        previous?.activate(options: [])
        onPaste(transcript)
    }

    private func copySelected() {
        guard model.results.indices.contains(model.selected) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(model.results[model.selected].text, forType: .string)
        close()
    }

    /// Cmd+Enter and Cmd+C copy; these never reach the field editor's doCommandBy, so they are key equivalents.
    private func command(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) else { return false }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let isC = event.charactersIgnoringModifiers?.lowercased() == "c"
        guard isReturn || isC else { return false }
        copySelected()
        return true
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ notification: Notification) { refresh() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.insertNewline(_:)): paste(at: model.selected)
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSStandardKeyBindingResponding.complete(_:)): close()
        default: return false
        }
        return true
    }

    // MARK: NSWindowDelegate

    /// Clicked elsewhere: the panel is gone, like Spotlight.
    func windowDidResignKey(_ notification: Notification) { close() }

    // MARK: Pure helpers (tested)

    /// Field + one row per result (one row for the empty message) + footer.
    nonisolated static func height(rows: Int) -> CGFloat {
        fieldHeight + rowHeight * CGFloat(max(rows, 1)) + footerHeight
    }

    /// Selection moved by `delta`, wrapping at both ends. 0 when there is nothing to select.
    nonisolated static func wrap(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + delta) % count + count) % count
    }

    /// Short age for the right edge of a row: "now", "2m", "1h" (same day), "Yesterday", "Nov 11", "Nov 11, 2025".
    nonisolated static func age(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "MMM d" : "MMM d, yyyy"
        return f.string(from: date)
    }

    // MARK: Snapshot

    /// The panel drawn to an image with `transcripts` as results for `query` (demo renderer). `size.width` is the
    /// panel width; the height follows the rows like the real panel. ImageRenderer cannot draw the vibrancy
    /// material, so the backdrop is the solid near-black the material settles on over a dark desktop.
    func snapshot(query: String, _ transcripts: [Transcript], size: NSSize = NSSize(width: 600, height: 380)) -> NSImage? {
        let height = Self.height(rows: transcripts.count)
        let content = QuickBody(query: query, results: transcripts, selected: 0, now: Date(), live: false, theme: .dark)
            .frame(width: size.width, height: height)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.dark.backdrop))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.dark.line, lineWidth: 1))
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        renderer.isOpaque = false
        renderer.proposedSize = ProposedViewSize(width: size.width, height: height)
        return renderer.nsImage
    }
}

// MARK: - AppKit pieces

/// A borderless panel that takes the keyboard without activating the app.
private final class Panel: NSPanel {
    var onCommand: (NSEvent) -> Bool = { _ in false }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { onCommand(event) || super.performKeyEquivalent(with: event) }
}

/// The vibrancy backdrop: rounded, 1 px hairline that follows light/dark.
private final class Backdrop: NSVisualEffectView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        tint()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); tint() }
    private func tint() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.borderColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.1).cgColor
    }
}

/// The big search field: no bezel, no focus ring, 20 pt.
private final class Field: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBezeled = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 20, weight: .regular)
        textColor = .labelColor
        lineBreakMode = .byTruncatingTail
        cell?.usesSingleLineMode = true
        cell?.isScrollable = true
        placeholderAttributedString = NSAttributedString(string: "Search dictation history", attributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.tertiaryLabelColor])
    }
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - SwiftUI pieces

/// What the rows show. Observed by LiveBody; the snapshot takes plain values instead.
@Observable @MainActor
final class QuickModel {
    var query = ""
    var results: [Transcript] = []
    var selected = 0
    var pick: (Int) -> Void = { _ in }
}

struct Theme {
    var primary: Color
    var secondary: Color
    var highlight: Color
    var line: Color
    var backdrop: Color
    /// System colors: right in light and dark over the vibrancy material.
    static let live = Theme(primary: .primary, secondary: .secondary, highlight: Color.accentColor.opacity(0.18), line: Color.primary.opacity(0.1), backdrop: .clear)
    /// Explicit colors for ImageRenderer, which resolves system colors against the process, not the view.
    static let dark = Theme(primary: .white, secondary: Color.white.opacity(0.55), highlight: Color(red: 0.25, green: 0.56, blue: 1).opacity(0.28), line: Color.white.opacity(0.1), backdrop: Color(red: 0.11, green: 0.11, blue: 0.12))
}

private struct LiveBody: View {
    var model: QuickModel
    var body: some View {
        QuickBody(query: model.query, results: model.results, selected: model.selected, now: Date(), live: true, theme: .live,
                  hover: { model.selected = $0 }, pick: { model.pick($0) })
    }
}

/// Field area, divider, rows, footer. `live` leaves the field area empty for the NSTextField on top of it.
struct QuickBody: View {
    var query: String
    var results: [Transcript]
    var selected: Int
    var now: Date
    var live: Bool
    var theme: Theme
    var hover: (Int) -> Void = { _ in }
    var pick: (Int) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: QuickPanel.fieldHeight)
            theme.line.frame(height: 1)
            if results.isEmpty {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? "No transcripts yet" : "No transcripts match")
                    .font(.system(size: 15)).foregroundStyle(theme.secondary)
                    .frame(maxWidth: .infinity).frame(height: QuickPanel.rowHeight)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { i, t in row(i, t) }
                }
                .padding(.vertical, 0)
            }
            footer.frame(height: QuickPanel.footerHeight)
        }
    }

    /// The snapshot's stand-in for the NSTextField: same glyph, size and placeholder.
    @ViewBuilder private var header: some View {
        if live {
            Color.clear
        } else {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .medium)).foregroundStyle(theme.secondary).frame(width: 22)
                if query.isEmpty {
                    Text("Search dictation history").font(.system(size: 20)).foregroundStyle(theme.secondary.opacity(0.6))
                } else {
                    HStack(spacing: 0) {
                        Text(query).font(.system(size: 20)).foregroundStyle(theme.primary)
                        RoundedRectangle(cornerRadius: 1).fill(theme.primary).frame(width: 2, height: 24).padding(.leading, 1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 18).padding(.trailing, 18)
        }
    }

    private func row(_ i: Int, _ t: Transcript) -> some View {
        HStack(spacing: 12) {
            Text(t.text).font(.system(size: 15)).foregroundStyle(theme.primary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if let app = t.app, !app.isEmpty {
                    Text(app).font(.system(size: 12)).foregroundStyle(theme.secondary).lineLimit(1)
                }
                Text(QuickPanel.age(t.at, now: now)).font(.system(size: 12)).foregroundStyle(theme.secondary).monospacedDigit()
            }
            .fixedSize().layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .frame(height: QuickPanel.rowHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(i == selected ? theme.highlight : .clear))
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onHover { if $0 { hover(i) } }
        .onTapGesture { pick(i) }
    }

    private var footer: some View {
        HStack(spacing: 0) {
            Text("\u{21A9} paste    \u{2318}\u{21A9} copy    esc close").font(.system(size: 11)).foregroundStyle(theme.secondary)
            Spacer()
        }
        .padding(.leading, 22)
    }
}
