import Foundation

/// Settings' microphone "Test" (`MicrophoneTest`): what the level meter shows. The same scale as the
/// Windows app (`microphone.rs`, `level`).
public enum MicLevel {
    /// A peak sample (0…1 of full scale) as the meter shows it: -60 dB and below empty, full scale full.
    public static func meter(peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        let db = 20 * log10(Double(peak))
        return min(max((db + 60) / 60, 0), 1)
    }

    /// The loudest sample, 0…1 of full scale, of little-endian PCM as a microphone hands it over;
    /// nil for a sample format not read here. Channels need no telling apart: the loudest of all.
    /// Called on the audio queue: no allocation.
    public static func peak(_ samples: UnsafeRawBufferPointer, float: Bool, bytesPerSample: Int) -> Float? {
        var peak: Float = 0
        switch (float, bytesPerSample) {
        case (true, 4):
            for at in stride(from: 0, to: samples.count - 3, by: 4) {
                let sample = abs(samples.loadUnaligned(fromByteOffset: at, as: Float.self))
                if sample > peak { peak = sample }   // (a NaN is never louder)
            }
        case (false, 2):
            for at in stride(from: 0, to: samples.count - 1, by: 2) {
                peak = max(peak, Float(samples.loadUnaligned(fromByteOffset: at, as: Int16.self).magnitude) / 32_768)
            }
        case (false, 4):
            for at in stride(from: 0, to: samples.count - 3, by: 4) {
                peak = max(peak, Float(samples.loadUnaligned(fromByteOffset: at, as: Int32.self).magnitude) / 2_147_483_648)
            }
        default:
            return nil
        }
        return min(peak, 1)
    }
}
