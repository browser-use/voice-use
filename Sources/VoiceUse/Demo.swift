import AppKit
import ImageIO
import UniformTypeIdentifiers

/// `VoiceUse --demo DIR`: every pill style through one dictation (contact sheet + GIF), the history window and the
/// quick panel, drawn with sample data. For the report and for judging pill styles when nobody can look at the
/// screen. Drawn by the real views, stepped by the pill's own clock, not mock-ups.
@MainActor
enum Demo {
    static let sample: [Transcript] = {
        let now = Date()
        let lines: [(Double, String, String)] = [
            (-120, "Slack", "ok so the plan is to ship v0.2 tonight, history plus the pill, and send the team the install command"),
            (-900, "Linear", "add a card for the latency dashboard, Tinybird for the telemetry, ElevenLabs for the transcripts"),
            (-3600, "Claude Code", "run the benchmark sweep on the new model and chart it against last week"),
            (-5400, "Mail", "thanks, the pricing page update is coming this week"),
            (-90000, "Notion", "roadmap: offline mode, a Linux build, latency under 200 ms"),
            (-93000, "Slack", "no, keep it simple, one command and two clicks, that's it"),
            (-180000, "X", "the dictionary is the whole trick, it spells every product name right"),
        ]
        return lines.enumerated().map { i, l in
            Transcript(id: Int64(i + 1), at: now.addingTimeInterval(l.0), text: l.2, seconds: Double(l.2.count) / 14, app: l.1, language: "en", audio: i % 2 == 0 ? URL(fileURLWithPath: "/tmp/demo.m4a") : nil)
        }
    }()

    /// `VoiceUse --preview SECONDS [style] [frost]`: the real pill on screen (system glass where there is some;
    /// `frost` forces the layer-drawn fallback), looping through a dictation with a synthetic voice over a bright
    /// backdrop window, for screenshots and CPU numbers. Prints the panel's window number and frame as JSON once it is up.
    static func preview(_ args: [String]) {
        let seconds = Double(args.first ?? "") ?? 20
        let style = args.count > 1 ? PillStyle(rawValue: args[1]) ?? PillStyle.saved : PillStyle.saved
        OrbView.forceFrost = args.contains("frost")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // The screen under the mouse: where Pill.appear() puts the pill.
        let mouse = NSEvent.mouseLocation
        let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let back = NSWindow(contentRect: NSRect(x: screen.midX - 260, y: screen.minY, width: 520, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        back.isReleasedWhenClosed = false
        let bg = NSView(frame: back.contentView!.bounds)
        bg.wantsLayer = true
        let grad = CAGradientLayer()
        grad.frame = bg.bounds
        grad.colors = [NSColor(srgbRed: 0.98, green: 0.62, blue: 0.3, alpha: 1).cgColor, NSColor(srgbRed: 0.55, green: 0.35, blue: 0.9, alpha: 1).cgColor, NSColor(srgbRed: 0.2, green: 0.7, blue: 0.8, alpha: 1).cgColor]
        grad.startPoint = CGPoint(x: 0, y: 0); grad.endPoint = CGPoint(x: 1, y: 1)
        bg.layer = grad
        let label = NSTextField(labelWithString: "runs started.  Gemini An  the public  s a guess, after the runs")
        label.font = NSFont.systemFont(ofSize: 22, weight: .semibold); label.textColor = .white
        label.frame = NSRect(x: 16, y: 60, width: 488, height: 60); label.maximumNumberOfLines = 2
        bg.addSubview(label)
        back.contentView = bg
        back.orderFrontRegardless()
        let pill = Pill()
        pill.style = style
        let voice = self.voice(frames: 90)
        let life = Lifecycle(talk: voice)
        var t = 0.0, frame = 0
        var printed = false
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                if t == 0 { pill.show(.recording(latched: false)) }
                if abs(t - life.latchAt) < 1.0 / 60 { pill.show(.recording(latched: true)) }
                if abs(t - life.talkEnd) < 1.0 / 60 { pill.show(.transcribing) }
                if abs(t - life.doneAt) < 1.0 / 60 { pill.done() }
                if t >= life.talkStart, frame < voice.count { pill.level(voice[frame]); frame += 1 } else { pill.level(0) }
                if !printed, let panel = pill.panel, panel.isVisible {
                    printed = true
                    let f = panel.frame
                    FileHandle.standardOutput.write(Data("{\"window\": \(panel.windowNumber), \"frame\": [\(Int(f.minX)), \(Int(f.minY)), \(Int(f.width)), \(Int(f.height))], \"glass\": \(pill.view.ownsWindowAlpha), \"style\": \"\(pill.style.rawValue)\"}\n".utf8))
                }
                t += 1.0 / 30
                if t > life.end + 1 { t = 0; frame = 0 }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { timer.invalidate(); app.terminate(nil) }
        app.run()
    }

    static func write(_ image: NSImage?, to url: URL) -> Bool {
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    /// An animated GIF from frames, `delay` seconds each, looping.
    static func gif(_ frames: [NSImage], delay: Double, to url: URL) -> Bool {
        guard !frames.isEmpty, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { return false }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for frame in frames {
            guard let cg = frame.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
            CGImageDestinationAddImage(dest, cg, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
        }
        return CGImageDestinationFinalize(dest)
    }

    /// A voice-like level curve: syllables as bursts, pauses between words. Deterministic.
    static func voice(frames n: Int) -> [Float] {
        (0..<n).map { i in
            let t = Double(i) / 30
            let syllable = max(0, sin(t * 2 * .pi * 4.2)) * (0.55 + 0.45 * sin(t * 1.3 + 0.4))
            let word = (sin(t * 2 * .pi * 0.7) > -0.5) ? 1.0 : 0.05
            let jitter = 0.08 * sin(t * 37.1) + 0.05 * sin(t * 53.7)
            return Float(max(0, min(1, (0.15 + 0.75 * syllable) * word + jitter)))
        }
    }

    /// `--demo DIR [--levels file.txt] [--style name|all] [--no-latch] [--reduce-motion]`. Levels: one float per line
    /// at 30 Hz (scripts/levels.sh). `--no-latch` keeps the dictation held (never hands-free); `--reduce-motion`
    /// renders the Reduce Motion variant.
    static func run(_ args: [String]) -> Bool {
        guard let dir = args.first else { return false }
        var styles = PillStyle.allCases
        var levels: [Float]?
        var source = "synthetic voice"
        var latch = true, reduce = false
        var i = 1
        while i < args.count {
            if args[i] == "--no-latch" { latch = false; source += " · held"; i += 1; continue }
            if args[i] == "--reduce-motion" { reduce = true; source += " · reduce motion"; i += 1; continue }
            switch (args[i], i + 1 < args.count ? args[i + 1] : nil) {
            case ("--levels", let path?):
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)"); return false }
                levels = text.split(whereSeparator: \.isNewline).compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }.map(PillBars.clamp)
                source = "levels: " + URL(fileURLWithPath: path).lastPathComponent
            case ("--style", "all"?): styles = PillStyle.allCases
            case ("--style", let name?):
                guard let style = PillStyle(rawValue: name.lowercased()) ?? PillStyle.allCases.first(where: { $0.displayName.lowercased() == name.lowercased() }) else {
                    fail("unknown style \(name): " + PillStyle.allCases.map(\.rawValue).joined(separator: ", ")); return false
                }
                styles = [style]
            default: fail("usage: --demo DIR [--levels file.txt] [--style name|all] [--no-latch] [--reduce-motion]"); return false
            }
            i += 2
        }
        return render(to: URL(fileURLWithPath: dir), styles: styles, levels: levels, source: source, latch: latch, reduce: reduce)
    }

    private static func fail(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }

    /// Per style: pill-NAME.png (a contact sheet of the lifecycle) and pill-NAME.gif (the lifecycle at 30 fps on a
    /// desktop-like background). Plus pill.gif (the first style, transparent), pill-message.png, history, quick.
    static func render(to dir: URL, styles: [PillStyle] = PillStyle.allCases, levels: [Float]? = nil, source: String = "synthetic voice", latch: Bool = true, reduce: Bool = false) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        let life = Lifecycle(talk: Array((levels ?? voice(frames: 120)).prefix(8 * 30)), latch: latch, reduce: reduce)
        for (n, style) in styles.enumerated() {
            let run = life.run(style)
            let canvas = NSSize(width: run.frames[0].size.width + 64, height: run.frames[0].size.height + 16)
            ok = write(sheet(run.stills, style: style, source: source, canvas: canvas), to: dir.appendingPathComponent("pill-\(style.rawValue).png")) && ok
            ok = gif(run.frames.map { onDesktop($0, canvas: canvas) }, delay: 1.0 / 30, to: dir.appendingPathComponent("pill-\(style.rawValue).gif")) && ok
            if n == 0 { ok = gif(run.frames, delay: 1.0 / 30, to: dir.appendingPathComponent("pill.gif")) && ok }
        }
        let pill = Pill()
        pill.style = styles.first ?? .classic
        pill.reduceMotion = false
        pill.show(.message("Nothing heard", tint: .systemOrange))
        pill.advance(by: 0.6)
        ok = write(pill.snapshot(), to: dir.appendingPathComponent("pill-message.png")) && ok
        ok = write(HistoryWindow.shared.snapshot(sample), to: dir.appendingPathComponent("history.png")) && ok
        ok = write(QuickPanel.shared.snapshot(query: "", Array(sample.prefix(3))), to: dir.appendingPathComponent("quick.png")) && ok
        FileHandle.standardOutput.write(Data("\(ok ? "rendered" : "some renders failed") \(styles.map(\.rawValue).joined(separator: ",")) in \(dir.path)\n".utf8))
        return ok
    }

    /// One dictation, scripted: appear, 0.6 s silence, talk (latched hands-free 60 % in), 1.4 s transcribing, done,
    /// hide. Stepped at 60 Hz like the screen, the level changing at 30 Hz like the meter.
    struct Lifecycle {
        let talk: [Float]
        var latch = true
        var reduce = false
        let talkStart = 0.6
        var talkEnd: Double { talkStart + Double(talk.count) / 30 }
        var latchAt: Double { talkStart + (Double(talk.count) * 0.6).rounded() / 30 }
        var doneAt: Double { talkEnd + 1.4 }
        var hideAt: Double { doneAt + PillMotion.doneHold }
        var end: Double { hideAt + PillMotion.exitDuration + 0.1 }

        func level(at t: Double) -> Float {
            let i = Int(((t - talkStart) * 30 + 1e-6).rounded(.down))
            return t >= talkStart && talk.indices.contains(i) ? talk[i] : 0
        }

        /// The contact sheet's 16 moments.
        var stills: [(label: String, time: Double)] {
            var s: [(String, Double)] = [("appear +0.00 s", 0), ("appear +0.08 s", 0.08), ("appear +0.20 s", 0.2), ("silence 0.50 s", 0.5)]
            // Voiced frames before the latch, ranked by level (silence before the first word would crowd them out).
            let before = Array(0..<max(1, Int((latchAt - talkStart) * 30))).filter { talk.indices.contains($0) && talk[$0] > 0.05 }
            let ranked = before.sorted { talk[$0] < talk[$1] }
            for q in [0.25, 0.55, 0.8, 1.0] where !ranked.isEmpty {
                let i = ranked[min(ranked.count - 1, Int(Double(ranked.count - 1) * q))]
                s.append((String(format: "talk level %.2f", talk[i]), talkStart + (Double(i) + 0.75) / 30))
            }
            s += [("latch +0.05 s", latchAt + 0.05), ("latch +0.25 s", latchAt + 0.25),
                  ("transcribing +0.15 s", talkEnd + 0.15), ("transcribing +0.60 s", talkEnd + 0.6), ("transcribing +1.10 s", talkEnd + 1.1),
                  ("done +0.06 s", doneAt + 0.06), ("done +0.20 s", doneAt + 0.2), ("hide +0.08 s", hideAt + 0.08)]
            return s.sorted { $0.1 < $1.1 }
        }

        /// GIF frames (every 1/30 s) and the stills (labelled), from one stepped run.
        @MainActor func run(_ style: PillStyle) -> (frames: [NSImage], stills: [(label: String, image: NSImage)]) {
            func key(_ t: Double) -> Int { Int((t * 1_000_000).rounded()) }
            let pill = Pill()
            pill.style = style
            pill.reduceMotion = reduce
            let gifTimes = (0..<Int(end * 30)).map { Double($0) / 30 }
            let stills = self.stills
            let events: [(Double, () -> Void)] = [
                (latchAt, { if latch { pill.show(.recording(latched: true)) } }),
                (talkEnd, { pill.show(.transcribing) }),
                (doneAt, { pill.done() }),
                (hideAt, { pill.hide() }),
            ]
            var points: [Int: Double] = [:]
            for t in (0..<Int(end * 60)).map({ Double($0) / 60 }) + gifTimes + stills.map(\.time) + events.map(\.0) { points[key(t)] = t }
            let gifKeys = Set(gifTimes.map(key))
            var frames: [NSImage] = [], shots: [Int: NSImage] = [:]
            var t = 0.0, fired = 0
            pill.show(.recording(latched: false))
            for (k, p) in points.sorted(by: { $0.key < $1.key }) {
                if p > t { pill.advance(by: p - t, level: level(at: p)); t = p }
                while fired < events.count && key(events[fired].0) <= k { events[fired].1(); fired += 1 }
                guard let image = pill.snapshot() else { continue }
                if gifKeys.contains(k) { frames.append(image) }
                shots[k] = image
            }
            return (frames, stills.compactMap { s in shots[key(s.time)].map { (s.label, $0) } })
        }
    }

    /// A 2x bitmap of `size` points drawn by `draw` (AppKit coordinates, origin bottom-left).
    static func bitmap(_ size: NSSize, _ draw: () -> Void) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    /// The pill centered on a dusky desktop-like gradient, so its shadow and translucency read.
    static func onDesktop(_ pill: NSImage, canvas: NSSize) -> NSImage {
        bitmap(canvas) { drawDesktop(pill, in: NSRect(origin: .zero, size: canvas)) }
    }

    private static func drawDesktop(_ pill: NSImage, in rect: NSRect) {
        NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.18, blue: 0.23, alpha: 1), ending: NSColor(srgbRed: 0.33, green: 0.37, blue: 0.45, alpha: 1))?.draw(in: rect, angle: 90)
        pill.draw(in: NSRect(x: rect.midX - pill.size.width / 2, y: rect.midY - pill.size.height / 2, width: pill.size.width, height: pill.size.height))
    }

    /// A 4-column grid of labelled stills under a title.
    static func sheet(_ stills: [(label: String, image: NSImage)], style: PillStyle, source: String, canvas: NSSize) -> NSImage {
        let columns = 4, label: CGFloat = 20, pad: CGFloat = 10, header: CGFloat = 34
        let rows = (stills.count + columns - 1) / columns
        let size = NSSize(width: CGFloat(columns) * (canvas.width + pad) + pad, height: header + CGFloat(rows) * (canvas.height + label + pad) + pad)
        return bitmap(size) {
            NSColor(white: 0.1, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            NSAttributedString(string: "Pill style: \(style.displayName)  ·  \(source)", attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor(white: 0.92, alpha: 1),
            ]).draw(at: NSPoint(x: pad, y: size.height - header + 8))
            for (i, still) in stills.enumerated() {
                let x = pad + CGFloat(i % columns) * (canvas.width + pad)
                let y = size.height - header - CGFloat(i / columns + 1) * (canvas.height + label + pad)
                drawDesktop(still.image, in: NSRect(x: x, y: y + label, width: canvas.width, height: canvas.height))
                NSAttributedString(string: still.label, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor(white: 0.7, alpha: 1),
                ]).draw(at: NSPoint(x: x + 2, y: y + 4))
            }
        }
    }
}
