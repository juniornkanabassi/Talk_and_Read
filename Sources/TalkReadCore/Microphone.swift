// The Mac's audio inputs (CoreAudio) and the choice of one for dictation. A saved choice is a device UID, stable across
// plugging and unplugging; nil follows the system default; `Microphone.automatic` follows it too, except that a
// Bluetooth headset's mic is swapped for the Mac's own (no Bluetooth call profile, so headphones keep full quality).
// No capture happens here.
import CoreAudio
import Foundation
import IOKit

public struct InputDevice: Equatable, Identifiable, Sendable {
    public let uid: String
    public let name: String
    public let isDefault: Bool
    /// Bluetooth or Bluetooth LE: opening its mic moves the headset to the call profile (lower quality, a second or so).
    public let isBluetooth: Bool
    public let isBuiltIn: Bool
    public var id: String { uid }
    public init(uid: String, name: String, isDefault: Bool, isBluetooth: Bool = false, isBuiltIn: Bool = false) {
        self.uid = uid; self.name = name; self.isDefault = isDefault; self.isBluetooth = isBluetooth; self.isBuiltIn = isBuiltIn
    }
}

public enum Microphone {
    /// The saved choice for "Automatic": the system default, but the Mac's own mic while the default is a Bluetooth headset.
    public static let automatic = "auto"

    /// The input to select explicitly (nil = leave it on the system default), and a notice when the saved UID is not
    /// connected. The saved choice itself is never touched, so it works again when the device returns. Automatic picks
    /// the built-in mic only while the default input is Bluetooth and the lid is open (a closed lid silences that mic).
    public static func resolve(_ uid: String?, in devices: [InputDevice], lidClosed: Bool = lidClosed())
        -> (device: InputDevice?, notice: String?) {
        guard let uid else { return (nil, nil) }
        if uid == automatic {
            guard devices.first(where: \.isDefault)?.isBluetooth == true, !lidClosed,
                  let builtIn = devices.first(where: \.isBuiltIn) else { return (nil, nil) }
            return (builtIn, nil)
        }
        if let device = devices.first(where: { $0.uid == uid }) { return (device, nil) }
        return (nil, fallbackNotice(devices))
    }

    /// "Mic not found, using MacBook Pro Microphone": the saved input is gone, the system default records instead.
    public static func fallbackNotice(_ devices: [InputDevice]) -> String {
        "Mic not found, using \(devices.first(where: \.isDefault)?.name ?? "the system default")"
    }

    /// Reopens the input under a running recording: `chosen` (the engine built for `uid`), else `systemDefault`. Returns the
    /// pill's notice once one is live: `built` when the chosen mic was already gone while building, the fallback notice
    /// when it was selected but would not start (it went away in between), nil when the chosen input or the default the
    /// user follows is recording. Throws when neither starts.
    public static func reopen(built: String?, chosen uid: String?, devices: () -> [InputDevice],
                              _ chosen: () throws -> Void, else systemDefault: () throws -> Void) throws -> String? {
        do { try chosen(); return built } catch {
            try systemDefault()
            return built ?? (uid == nil ? nil : fallbackNotice(devices()))
        }
    }

    /// "System default (MacBook Pro Microphone)", for the pickers.
    public static func defaultLabel(_ devices: [InputDevice]) -> String {
        devices.first(where: \.isDefault).map { "System default (\($0.name))" } ?? "System default"
    }

    /// "Automatic (MacBook Pro Microphone)": the device Automatic would record from right now.
    public static func automaticLabel(_ devices: [InputDevice], lidClosed: Bool = lidClosed()) -> String {
        let using = resolve(automatic, in: devices, lidClosed: lidClosed).device ?? devices.first(where: \.isDefault)
        return using.map { "Automatic (\($0.name))" } ?? "Automatic"
    }

    /// How long to wait for the first audio buffer: a Bluetooth mic first switches the headset to its call profile, and a
    /// wired one can take over a second to settle (it missed 1 s on 19 Nov).
    public static func firstBufferLimit(bluetooth: Bool) -> Double { bluetooth ? 4 : 2 }

    /// The device a recording really uses: the chosen one, else the system default.
    public static func effective(_ uid: String?, in devices: [InputDevice]) -> InputDevice? {
        devices.first { $0.uid == uid } ?? devices.first(where: \.isDefault)
    }

    /// The MacBook lid is shut (clamshell). False on Macs without a lid or when it cannot be read.
    public static func lidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    /// Every visible device with an input stream, in CoreAudio's order.
    public static func inputs() -> [InputDevice] { devices().map(\.device) }

    public static func deviceID(uid: String) -> AudioDeviceID? { devices().first { $0.device.uid == uid }?.id }

    /// The system default input, read directly (no walk over every device).
    public static func defaultInputID() -> AudioDeviceID? {
        var id: AudioDeviceID = 0
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// The rate the device runs at now, as Audio MIDI Setup shows it; nil when it cannot be read.
    public static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var a = address(kAudioDevicePropertyNominalSampleRate)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    /// The system default output is Bluetooth (AirPods), or cannot be read: making an input engine joins the mic to the
    /// default output, which could move a headset to its call profile.
    public static func defaultOutputMayBeBluetooth() -> Bool {
        var id: AudioDeviceID = 0, transport: UInt32 = 0
        var a = address(kAudioHardwarePropertyDefaultOutputDevice), t = address(kAudioDevicePropertyTransportType)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size), transportSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr,
              AudioObjectGetPropertyData(id, &t, 0, nil, &transportSize, &transport) == noErr else { return true }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Calls `onChange` (on the main queue) when a device is plugged in or removed, or the default input changes.
    /// ponytail: listeners live for the process; add removal if anything but the app-wide list ever observes.
    public static func observe(_ onChange: @escaping @Sendable () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var a = address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in onChange() }
        }
    }

    // MARK: CoreAudio

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [(id: AudioDeviceID, device: InputDevice)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        let current = defaultInputID() ?? 0
        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamsSize) == noErr, streamsSize > 0 else { return nil }
            var hidden: UInt32 = 0
            var h = address(kAudioDevicePropertyIsHidden)
            var hiddenSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &h, 0, nil, &hiddenSize, &hidden) == noErr, hidden != 0 { return nil }
            guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            var transport: UInt32 = 0
            var t = address(kAudioDevicePropertyTransportType)
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(id, &t, 0, nil, &transportSize, &transport)
            let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
            return (id, InputDevice(uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid, isDefault: id == current,
                                    isBluetooth: bluetooth, isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn))
        }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
