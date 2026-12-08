import Foundation

/// Protocol v1 optional audio extension. Capture produces mono signed 16-bit PCM at 24 kHz.
public enum AppAudioPacket {
    public static let sampleRate = 24_000
    public static let maxFrames = 2_400 // 100 ms
    public static let headerBytes = 8

    /// Converts the native mono Float32 samples, suppressing empty/silent packets.
    public static func pcm(_ samples: UnsafeBufferPointer<Float>) -> Data? {
        guard (1...maxFrames).contains(samples.count) else { return nil }
        var result = Data(capacity: samples.count * 2)
        var audible = false
        for sample in samples {
            let value = sample.isFinite ? min(32767, max(-32768, (sample * 32768).rounded())) : 0
            let bits = UInt16(bitPattern: Int16(value))
            result.append(UInt8(truncatingIfNeeded: bits))
            result.append(UInt8(truncatingIfNeeded: bits >> 8))
            audible = audible || bits != 0
        }
        return audible ? result : nil
    }

    public static func encode(pcm: Data, subscription: UInt32) -> Data? {
        let frames = pcm.count / 2
        guard subscription != 0, pcm.count.isMultiple(of: 2), (1...maxFrames).contains(frames) else { return nil }
        var data = Data(capacity: headerBytes + pcm.count)
        data.append(contentsOf: [3, 1, UInt8(truncatingIfNeeded: frames), UInt8(truncatingIfNeeded: frames >> 8)])
        var id = subscription.littleEndian
        withUnsafeBytes(of: &id) { data.append(contentsOf: $0) }
        data.append(pcm)
        return data
    }
}
