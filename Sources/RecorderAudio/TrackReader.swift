import Foundation
import AVFoundation

/// Reads the separate tracks of a recording (`RecordingWriter`: 1 mix, 2 mic, 3 system) as mono
/// float32 through AVFoundation.
///
/// Read tracks through this, not ffmpeg: the file carries one `iTunSMPB` tag for the AAC encoder's
/// 2112-sample start-up, and ffmpeg applies it to the last track only — its tracks 1 and 2 come out
/// 44 ms later than track 3. AVFoundation trims every track, so they share one timeline.
public enum TrackReader {
    public enum ReadError: Error {
        case missingTrack(index: Int, found: Int)
        case cannotRead(String)
    }

    /// How many audio tracks the file has (0 if it cannot be opened).
    public static func trackCount(_ url: URL) async -> Int {
        (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count) ?? 0
    }

    /// Streams two tracks (0-based positions) at `sampleRate`, in step: every call of `body` gets
    /// the same number of samples of each, for the same moment. A track that ends early is padded
    /// with silence so both end together.
    public static func streamPair(_ url: URL, _ first: Int, _ second: Int, sampleRate: Int,
                                  _ body: (_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ count: Int) -> Void)
        async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        for index in [first, second] where index >= tracks.count {
            throw ReadError.missingTrack(index: index, found: tracks.count)
        }
        let reader = try AVAssetReader(asset: asset)
        let outA = AVAssetReaderTrackOutput(track: tracks[first], outputSettings: pcmSettings(sampleRate))
        let outB = AVAssetReaderTrackOutput(track: tracks[second], outputSettings: pcmSettings(sampleRate))
        reader.add(outA)
        reader.add(outB)
        guard reader.startReading() else {
            throw ReadError.cannotRead(String(describing: reader.error))
        }

        var queueA: [Float] = [], queueB: [Float] = []
        var doneA = false, doneB = false
        while true {
            // Keep both decoders moving: the reader stalls if one output is left far behind.
            if !doneA && (queueA.count <= queueB.count || doneB) {
                doneA = !pull(outA, into: &queueA)
            } else if !doneB {
                doneB = !pull(outB, into: &queueB)
            }
            if doneA && doneB {
                let n = max(queueA.count, queueB.count)
                queueA += repeatElement(0, count: n - queueA.count)
                queueB += repeatElement(0, count: n - queueB.count)
            }
            let n = min(queueA.count, queueB.count)
            if n > 0 {
                queueA.withUnsafeBufferPointer { a in
                    queueB.withUnsafeBufferPointer { b in body(a.baseAddress!, b.baseAddress!, n) }
                }
                queueA.removeFirst(n)
                queueB.removeFirst(n)
            }
            if doneA && doneB { break }
        }
        if reader.status == .failed { throw ReadError.cannotRead(String(describing: reader.error)) }
    }

    private static func pcmSettings(_ sampleRate: Int) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
         AVLinearPCMIsNonInterleaved: false]
    }

    /// Appends the next decoded buffer of `output` to `queue`; false at the end of the track.
    private static func pull(_ output: AVAssetReaderTrackOutput, into queue: inout [Float]) -> Bool {
        guard let buffer = output.copyNextSampleBuffer() else { return false }
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return true }
        let bytes = CMBlockBufferGetDataLength(block)
        let start = queue.count
        queue.append(contentsOf: repeatElement(0, count: bytes / MemoryLayout<Float>.size))
        queue.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes,
                                           destination: raw.baseAddress! + start * MemoryLayout<Float>.size)
        }
        return true
    }
}

/// Collects a mono float stream at one rate and hands it back at another (AVAudioConverter, fed
/// in one-second batches). For offline use: allocates freely.
public final class StreamResampler {
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    private let batch: Int
    private var staged: [Float] = []
    public private(set) var samples: [Float] = []

    public init?(from inputRate: Int, to outputRate: Int) {
        guard let i = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(inputRate), channels: 1, interleaved: false),
              let o = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(outputRate), channels: 1, interleaved: false),
              let c = AVAudioConverter(from: i, to: o) else { return nil }
        input = i; output = o; converter = c; batch = inputRate
        staged.reserveCapacity(batch)
    }

    public func append(_ p: UnsafePointer<Float>, _ n: Int) {
        staged.append(contentsOf: UnsafeBufferPointer(start: p, count: n))
        if staged.count >= batch { convert(final: false) }
    }

    /// Converts what is left and returns everything. Call once, at the end.
    public func finish() -> [Float] {
        convert(final: true)
        return samples
    }

    private func convert(final: Bool) {
        let n = staged.count
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(max(n, 1))) else { return }
        inBuffer.frameLength = AVAudioFrameCount(n)
        if n > 0 { staged.withUnsafeBufferPointer { inBuffer.floatChannelData![0].update(from: $0.baseAddress!, count: n) } }
        staged.removeAll(keepingCapacity: true)
        let capacity = AVAudioFrameCount(Double(n) * output.sampleRate / input.sampleRate) + 1024
        var fed = false
        while true {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
                if fed || n == 0 {
                    inputStatus.pointee = final ? .endOfStream : .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return inBuffer
            }
            let got = Int(outBuffer.frameLength)
            if got > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: outBuffer.floatChannelData![0], count: got))
            }
            if status == .error || status == .endOfStream || status == .inputRanDry || got == 0 { break }
        }
    }
}
