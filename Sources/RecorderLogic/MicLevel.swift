import CoreAudioTypes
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

    /// How a microphone lays out one sample, read from its stream description: 32-bit floats, or
    /// signed integers of 2, 3 or 4 bytes with any number of bits in them (16; 24 packed in three
    /// bytes; 24 in four, at the top or at the bottom; 32), either byte order. Nil: not read here
    /// (compressed, unsigned, 8-bit, 64-bit).
    public struct Format: Equatable, Sendable {
        let float: Bool
        /// One sample in memory.
        let bytes: Int
        let bigEndian: Bool
        /// Integers: how far left the sample's bytes go, read as a number, for its top bit to be bit 31.
        let shift: UInt32

        public init?(_ stream: AudioStreamBasicDescription) {
            guard stream.mFormatID == kAudioFormatLinearPCM else { return nil }
            let flags = stream.mFormatFlags
            // Channels one after another (not interleaved): a frame is one channel's sample. The
            // loudest sample is the same either way, so the channels need no telling apart.
            let channels = flags & kAudioFormatFlagIsNonInterleaved == 0 ? Int(stream.mChannelsPerFrame) : 1
            let frame = Int(stream.mBytesPerFrame), bits = Int(stream.mBitsPerChannel)
            guard channels > 0, frame > 0, frame % channels == 0 else { return nil }
            bytes = frame / channels
            bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
            float = flags & kAudioFormatFlagIsFloat != 0
            if float {
                guard bytes == 4, bits == 32 else { return nil }
                shift = 0
            } else {
                guard flags & kAudioFormatFlagIsSignedInteger != 0, (2...4).contains(bytes),
                      bits > 8, bits <= bytes * 8 else { return nil }
                // Fewer bits than the bytes hold: at the top when the format says so, else at the bottom.
                let atTheTop = flags & kAudioFormatFlagIsPacked == 0 && flags & kAudioFormatFlagIsAlignedHigh != 0
                shift = UInt32(32 - bytes * 8 + (atTheTop ? 0 : bytes * 8 - bits))
            }
        }
    }

    /// The loudest sample, 0…1 of full scale, of PCM as a microphone hands it over.
    /// Called on the audio queue: no allocation.
    public static func peak(_ samples: UnsafeRawBufferPointer, as format: Format) -> Float {
        if format.float {
            var peak: Float = 0
            for at in stride(from: 0, to: samples.count - 3, by: 4) {
                let bits = samples.loadUnaligned(fromByteOffset: at, as: UInt32.self)
                let sample = abs(Float(bitPattern: format.bigEndian ? bits.bigEndian : bits.littleEndian))
                if sample > peak { peak = sample }   // (a NaN is never louder)
            }
            return min(peak, 1)
        }
        let bytes = format.bytes
        var loudest: UInt32 = 0
        for at in stride(from: 0, to: samples.count - bytes + 1, by: bytes) {
            var value: UInt32 = 0   // the sample's bytes, the most significant first
            for byte in 0..<bytes {
                value = value << 8 | UInt32(samples[at + (format.bigEndian ? byte : bytes - 1 - byte)])
            }
            loudest = max(loudest, Int32(bitPattern: value << format.shift).magnitude)
        }
        return Float(loudest) / 2_147_483_648
    }

    /// The meter between two looks at the microphone. A look (every 50 ms) that finds no new buffer
    /// keeps the level it had: buffers come less often than looks, and an empty bar in between is a
    /// flicker. The bar falls only when buffers stop coming.
    public struct Meter: Sendable {
        /// Looks with no new buffer before the bar falls (a quarter of a second).
        public static let looksBeforeItFalls = 5

        public private(set) var level = 0.0
        private var seen: UInt32 = 0
        private var looksWithout = 0

        public init() {}

        /// `buffers`: how many came so far (it may wrap). `peak`: the loudest sample since it was
        /// last asked; asked only when a buffer came, so a peak is never taken and thrown away.
        public mutating func look(buffers: UInt32, peak: () -> Float) {
            if buffers != seen {
                seen = buffers
                looksWithout = 0
                level = MicLevel.meter(peak: peak())
            } else {
                looksWithout += 1
                if looksWithout >= Self.looksBeforeItFalls { level = 0 }
            }
        }
    }
}
