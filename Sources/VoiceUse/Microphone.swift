import CoreAudio
import Foundation

/// The Mac's audio inputs, through Core Audio. Voice Use records from the system default input (what
/// System Settings > Sound > Input shows); picking a mic here changes that same setting.
enum Microphone {
    struct Input: Equatable {
        let id: AudioDeviceID
        let name: String
        let transport: UInt32
        var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    }

    static var preserveBluetoothAudio: Bool {
        get { UserDefaults.standard.object(forKey: "preserveBluetoothAudio") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "preserveBluetoothAudio") }
    }

    static func recordingInput(current: Input?, inputs: [Input], preserveBluetoothAudio: Bool) -> Input? {
        guard preserveBluetoothAudio, current?.isBluetooth == true else { return current }
        return inputs.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
            ?? inputs.first { !$0.isBluetooth }
            ?? current
    }

    /// A separate microphone prevents Bluetooth headphones from switching to their lower-quality call mode.
    static func prepareForRecording() {
        let current = current()
        guard preserveBluetoothAudio, current?.isBluetooth == true,
              let preferred = recordingInput(current: current, inputs: inputs(), preserveBluetoothAudio: true),
              preferred.id != current?.id else { return }
        select(preferred.id)
    }

    private static func input(_ id: AudioDeviceID) -> Input? {
        guard let name = name(id) else { return nil }
        var a = address(kAudioDevicePropertyTransportType)
        var transport = kAudioDeviceTransportTypeUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &transport)
        return Input(id: id, name: name, transport: transport)
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func name(_ id: AudioDeviceID) -> String? {
        var a = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, list) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    /// Every device with at least one input channel, in Core Audio's order.
    static func inputs() -> [Input] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasInput).compactMap(input)
    }

    /// The input Voice Use records from right now.
    static func current() -> Input? {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return input(id)
    }

    /// Makes `id` the system default input (the same switch as System Settings > Sound > Input).
    @discardableResult
    static func select(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    /// Calls `change` on the main queue whenever the default input changes (here, in System Settings, or a mic
    /// plugged in or out).
    static func watch(_ change: @escaping () -> Void) {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main) { _, _ in change() }
    }
}
