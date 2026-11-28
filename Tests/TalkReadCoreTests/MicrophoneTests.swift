import AVFoundation
import XCTest
@testable import TalkReadCore

/// Device choice with an injected device list, plus a headless listing of this Mac's inputs. Nothing records.
final class MicrophoneTests: XCTestCase {
    private let builtIn = InputDevice(uid: "BuiltInMic", name: "MacBook Pro Microphone", isDefault: true)
    private let usb = InputDevice(uid: "UsbMic", name: "Shure MV7", isDefault: false)

    func testNilFollowsTheSystemDefault() {
        let r = Microphone.resolve(nil, in: [builtIn, usb])
        XCTAssertNil(r.device); XCTAssertNil(r.notice)
    }

    func testSavedDeviceIsSelected() {
        let r = Microphone.resolve("UsbMic", in: [builtIn, usb])
        XCTAssertEqual(r.device, usb); XCTAssertNil(r.notice)
    }

    func testMissingDeviceFallsBackToTheDefaultWithANotice() {
        let r = Microphone.resolve("UsbMic", in: [builtIn])
        XCTAssertNil(r.device, "the system default is used")
        XCTAssertEqual(r.notice, "Mic not found, using MacBook Pro Microphone")
        XCTAssertEqual(Microphone.resolve("UsbMic", in: []).notice, "Mic not found, using the system default")
    }

    func testDefaultLabel() {
        XCTAssertEqual(Microphone.defaultLabel([usb, builtIn]), "System default (MacBook Pro Microphone)")
        XCTAssertEqual(Microphone.defaultLabel([]), "System default")
    }

    func testThisMacHasAnInputAndResolvesItsUID() throws {
        let inputs = Microphone.inputs()
        let first = try XCTUnwrap(inputs.first, "no input device on this Mac")
        XCTAssertEqual(Set(inputs.map(\.uid)).count, inputs.count, "UIDs are unique")
        XCTAssertNotNil(Microphone.deviceID(uid: first.uid))
        XCTAssertNil(Microphone.deviceID(uid: "no-such-device"))
        XCTAssertLessThanOrEqual(inputs.filter(\.isDefault).count, 1)
    }

    func testSettingRoundTripsAndIsTolerant() throws {
        var s = Settings()
        XCTAssertNil(s.dictationMicrophone)
        s.dictationMicrophone = "UsbMic"
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s)).dictationMicrophone, "UsbMic")
        XCTAssertNil(try JSONDecoder().decode(Settings.self, from: Data(#"{"voiceID":"bf_emma"}"#.utf8)).dictationMicrophone)
        XCTAssertNil(try JSONDecoder().decode(Settings.self, from: Data(#"{"dictationMicrophone":7}"#.utf8)).dictationMicrophone)
        s.dictationMicrophone = ""
        XCTAssertNil(s.validated().dictationMicrophone)
        XCTAssertThrowsError(try s.set("dictationMicrophone", to: "UsbMic"))
    }

    // MARK: AirPods (18 Nov: dictation caught nothing with AirPods Pro 2 connected)

    private let mac = InputDevice(uid: "BuiltInMic", name: "MacBook Pro Microphone", isDefault: false, isBuiltIn: true)
    private let airPods = InputDevice(uid: "AirPods", name: "Junior's AirPods Pro", isDefault: true, isBluetooth: true)

    func testAutomaticSwapsABluetoothDefaultForTheMacsOwnMic() {
        let r = Microphone.resolve(Microphone.automatic, in: [mac, airPods], lidClosed: false)
        XCTAssertEqual(r.device, mac); XCTAssertNil(r.notice)
        XCTAssertEqual(Microphone.automaticLabel([mac, airPods], lidClosed: false), "Automatic (MacBook Pro Microphone)")
    }

    func testAutomaticFollowsAWiredOrBuiltInDefault() {
        let r = Microphone.resolve(Microphone.automatic, in: [builtIn, usb], lidClosed: false)
        XCTAssertNil(r.device, "the system default is left alone"); XCTAssertNil(r.notice)
        let wiredDefault = InputDevice(uid: "UsbMic", name: "Shure MV7", isDefault: true)
        XCTAssertNil(Microphone.resolve(Microphone.automatic, in: [mac, wiredDefault], lidClosed: false).device)
        XCTAssertEqual(Microphone.automaticLabel([mac, wiredDefault], lidClosed: false), "Automatic (Shure MV7)")
    }

    func testAutomaticKeepsTheHeadsetWhenTheLidIsShutOrThereIsNoBuiltInMic() {
        XCTAssertNil(Microphone.resolve(Microphone.automatic, in: [mac, airPods], lidClosed: true).device, "a shut lid silences the Mac's mic")
        XCTAssertNil(Microphone.resolve(Microphone.automatic, in: [airPods, usb], lidClosed: false).device)
        XCTAssertEqual(Microphone.automaticLabel([airPods], lidClosed: false), "Automatic (Junior's AirPods Pro)")
        XCTAssertNil(Microphone.resolve(Microphone.automatic, in: [], lidClosed: false).notice, "never a not-found notice")
    }

    func testBluetoothMicsGetLongerForTheirFirstBuffer() {
        XCTAssertEqual(Microphone.firstBufferLimit(bluetooth: false), 2)
        XCTAssertGreaterThanOrEqual(Microphone.firstBufferLimit(bluetooth: true), 3, "the call-profile switch takes a second or two")
        XCTAssertEqual(Microphone.effective(nil, in: [mac, airPods]), airPods)
        XCTAssertEqual(Microphone.effective("BuiltInMic", in: [mac, airPods]), mac)
        XCTAssertEqual(Microphone.effective("gone", in: [mac, airPods]), airPods, "an unplugged choice records from the default")
    }

    func testThisMacReportsTransportTypesAndLidState() {
        let inputs = Microphone.inputs()
        XCTAssertFalse(inputs.contains { $0.isBluetooth && $0.isBuiltIn })
        _ = Microphone.lidClosed()   // reads IOKit only; must not crash on any Mac
    }

    /// A headset switching profile mid-recording changes the buffers' format (48 kHz stereo to 16 or 24 kHz mono). The
    /// converter must follow, keeping 16 kHz mono out at the right length, never feeding the old converter new buffers.
    func testTapFollowsTheDevicesOwnRateNotAStaleEngineFormat() throws {
        let stale = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let fixed = StreamConverter.tapFormat(client: stale, hardwareRate: 44_100, hardwareChannels: 2)
        XCTAssertEqual(fixed.sampleRate, 44_100)
        XCTAssertEqual(fixed.channelCount, 2)
        XCTAssertNotNil(StreamConverter(from: fixed))
        XCTAssertEqual(StreamConverter.tapFormat(client: stale, hardwareRate: 48_000, hardwareChannels: 2), stale)
        XCTAssertEqual(StreamConverter.tapFormat(client: stale, hardwareRate: nil, hardwareChannels: 0), stale)
        for rate in [8_000.0, 16_000, 22_050, 32_000, 88_200, 96_000, 176_400, 192_000] {
            XCTAssertEqual(StreamConverter.tapFormat(client: stale, hardwareRate: rate, hardwareChannels: 1).sampleRate, rate)
        }
    }

    func testConverterFollowsAFormatChangeMidStream() throws {
        let a2dp = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let hfp = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))
        let narrow = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let converter = try XCTUnwrap(StreamConverter(from: a2dp))
        func tone(_ f: AVAudioFormat, seconds: Double) throws -> AVAudioPCMBuffer {
            let n = AVAudioFrameCount(f.sampleRate * seconds)
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: n))
            b.frameLength = n
            for c in 0..<Int(f.channelCount) {
                for i in 0..<Int(n) { b.floatChannelData![c][i] = 0.5 * sin(2 * .pi * 440 * Float(i) / Float(f.sampleRate)) }
            }
            return b
        }
        var out = 0, loud: Float = 0
        for f in [a2dp, a2dp, hfp, hfp, narrow, a2dp] {
            for _ in 0..<5 {
                let o = try XCTUnwrap(converter.convert(try tone(f, seconds: 0.1)), "no output at \(f.sampleRate) Hz")
                XCTAssertEqual(o.format, StreamConverter.format)
                out += Int(o.frameLength)
                loud = max(loud, StreamConverter.level(UnsafeBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength))))
            }
        }
        XCTAssertEqual(converter.formatChanges, 3)
        XCTAssertEqual(Double(out), 3 * 16_000, accuracy: 16_000 * 0.05, "3 s in, about 3 s of 16 kHz out")
        XCTAssertGreaterThan(loud, 0.5, "the tone survives every format")
        XCTAssertNil(StreamConverter(from: AVAudioFormat()), "a format with no rate is refused, not converted")
    }

    /// A mid-recording reopen reports the default taking over, including a chosen mic that was selected and then would
    /// not start (Sol final review N1): the pill used to keep saying "Listening" on the chosen mic's name.
    func testReopenReportsTheDefaultTakingOver() throws {
        struct Gone: Error {}
        let devices = [builtIn, usb]
        var listed = 0, defaults = 0
        let list = { listed += 1; return devices }
        let notFound = Microphone.fallbackNotice(devices)
        XCTAssertNil(try Microphone.reopen(built: nil, chosen: usb.uid, devices: list, {}, else: { defaults += 1 }),
                     "the chosen mic reopened: no notice")
        XCTAssertEqual(defaults, 0)
        XCTAssertEqual(try Microphone.reopen(built: "Mic not found, using X", chosen: usb.uid, devices: list, {}, else: {}),
                       "Mic not found, using X", "already gone while building: that notice")
        XCTAssertEqual(try Microphone.reopen(built: nil, chosen: usb.uid, devices: list, { throw Gone() }, else: { defaults += 1 }),
                       notFound, "selected, then would not start: the default records and the pill says so")
        XCTAssertEqual(defaults, 1)
        XCTAssertNil(try Microphone.reopen(built: nil, chosen: nil, devices: list, { throw Gone() }, else: {}),
                     "following the default anyway: nothing to announce")
        XCTAssertEqual(listed, 1, "the device list is read only when a notice is needed")
        XCTAssertThrowsError(try Microphone.reopen(built: nil, chosen: usb.uid, devices: list, { throw Gone() }, else: { throw Gone() }))
    }

    func testAlphaIsRecognisedFromItsBundleID() {
        XCTAssertTrue(Paths.isAlpha(bundleID: "com.juniornkanabassi.TalkAndRead.alpha"))
        XCTAssertFalse(Paths.isAlpha(bundleID: "com.juniornkanabassi.TalkAndRead"))
        XCTAssertFalse(Paths.isAlpha(bundleID: nil))
        XCTAssertFalse(Paths.isAlpha, "the test runner is not the alpha")
    }
}
