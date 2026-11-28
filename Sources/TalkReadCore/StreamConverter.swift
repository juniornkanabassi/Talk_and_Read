// Any input format -> 16 kHz mono Float32 for the recogniser, one buffer at a time (no clicks at buffer seams). It
// follows a format change mid-stream: a Bluetooth headset moving to its call profile (48 -> 16 or 24 kHz, stereo -> mono)
// rebuilds the converter instead of feeding it buffers it was not made for.
import AVFoundation

public final class StreamConverter {
    public static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter
    /// How many times the input format changed under it (logged by the recorder).
    public private(set) var formatChanges = 0

    public init?(from input: AVAudioFormat) {
        guard input.sampleRate > 0, input.channelCount > 0, let c = AVAudioConverter(from: input, to: Self.format) else { return nil }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format != converter.inputFormat {
            guard let c = AVAudioConverter(from: buffer.format, to: Self.format) else { return nil }
            converter = c
            formatChanges += 1
        }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if fed { inputStatus.pointee = .noDataNow; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }

    /// RMS in dBFS mapped so -50 dB (room tone) is 0 and 0 dB is 1.
    /// The format to install the input tap with. AVAudioEngine's input `client` format can still carry the previous
    /// device's rate after a device change (the ZOOM at 44.1 kHz read as 48 kHz, 28 Nov), and a tap at the wrong rate is
    /// refused; the device's own rate wins, so any rate and sample format the mic runs at records.
    public static func tapFormat(client: AVAudioFormat, hardwareRate: Double?, hardwareChannels: AVAudioChannelCount) -> AVAudioFormat {
        let rate = hardwareRate.flatMap { $0 > 0 ? $0 : nil } ?? client.sampleRate
        let channels = hardwareChannels > 0 ? hardwareChannels : client.channelCount
        guard rate != client.sampleRate || channels != client.channelCount,
              let fixed = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels) else { return client }
        return fixed
    }

    public static func level(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        return min(1, max(0, (20 * log10(max(rms, 1e-6)) + 50) / 50))
    }
}
