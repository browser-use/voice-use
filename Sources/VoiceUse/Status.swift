import AppKit
import AVFoundation
import Foundation

/// ~/Library/Application Support/Voice Use/status.json: what the running app sees (permissions, state, version),
/// rewritten on every change. For `VoiceUse --status` and tests from a shell, which cannot see the app's own TCC grants.
enum Status {
    static let file = Config.support.appendingPathComponent("status.json")

    static func write(state: String, armed: Bool, quickPanel: Bool = false) {
        let object: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            "state": state,
            "accessibility": Hotkey.trusted,
            "tap": armed,
            "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            "secure_input": Hotkey.secureInput,
            "quick_panel": quickPanel,
            "mic": Microphone.current()?.name ?? "none",
            "at": ISO8601DateFormatter().string(from: Date()),
        ]
        try? FileManager.default.createDirectory(at: Config.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) { try? data.write(to: file, options: .atomic) }
    }

    static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// macOS's "Press 🌐 key to" setting (System Settings > Keyboard). Anything but "Do Nothing" fires on every Fn
/// release, so the installer and the menu set it to 0.
enum FnKey {
    static let domain = "com.apple.HIToolbox" as CFString
    static var doesNothing: Bool { (CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain) as? Int) == 0 }
    static func makeItDoNothing() {
        CFPreferencesSetAppValue("AppleFnUsageType" as CFString, 0 as CFNumber, domain)
        CFPreferencesAppSynchronize(domain)
    }
}
