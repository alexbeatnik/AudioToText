import AVFoundation
import Foundation
import Testing

@testable import AudioToTextCore

struct AudioDecoderTests {
    /// Writes a stereo 44.1 kHz sine wave, the kind of input the decoder has
    /// to downmix and resample.
    private func makeTone(seconds: Double, ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            let data = buffer.floatChannelData![channel]
            for i in 0..<Int(frames) {
                data[i] = 0.5 * sin(2 * .pi * 440 * Float(i) / 44_100)
            }
        }
        let settings: [String: Any] =
            ext == "m4a"
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2]
            : [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
        return url
    }

    @Test(arguments: ["wav", "caf", "m4a"])
    func decodesToSixteenKilohertzMono(ext: String) async throws {
        let url = try makeTone(seconds: 2, ext: ext)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try await AudioDecoder.decode(url: url)
        // Lossy codecs add a little priming/padding, hence the tolerance.
        #expect(abs(samples.count - 2 * AudioDecoder.sampleRate) < 3_000)
        #expect(samples.map(abs).max()! > 0.3)

        let duration = try #require(await AudioDecoder.duration(of: url))
        #expect(abs(duration - 2) < 0.2)
    }

    @Test func prependsLeadingSilenceInPlace() async throws {
        let url = try makeTone(seconds: 1, ext: "wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let plain = try await AudioDecoder.decode(url: url)
        let padded = try await AudioDecoder.decode(url: url, leadingSilence: 0.5)
        let padding = AudioDecoder.sampleRate / 2
        #expect(padded.prefix(padding).allSatisfy { $0 == 0 })
        // How many samples the resampler flushes at the very end can differ
        // between two reads of the same file (seen on GitHub's macOS runners),
        // so compare the audio both reads share.
        let body = padded.dropFirst(padding)
        #expect(abs(body.count - plain.count) <= 32)
        let shared = min(body.count, plain.count)
        #expect(body.prefix(shared).elementsEqual(plain.prefix(shared)))
    }

    @Test func probesTracksAndRejectsMissingTrack() async throws {
        let url = try makeTone(seconds: 1, ext: "m4a")
        defer { try? FileManager.default.removeItem(at: url) }

        let info = await AudioDecoder.probe(url)
        #expect(info.audioTracks.count == 1)
        #expect(info.audioTracks.first?.codec == "aac")
        #expect(info.audioTracks.first?.channels == 2)
        #expect(abs((info.duration ?? 0) - 1) < 0.2)

        await #expect(throws: AudioDecoderError.self) {
            _ = try await AudioDecoder.decode(url: url, track: 3)
        }
    }

    @Test func reportsProgressAndHonorsCancellation() async throws {
        let url = try makeTone(seconds: 20, ext: "wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let values = Recorder()
        _ = try await AudioDecoder.decode(url: url, progress: values.append)
        let reported = values.all
        #expect(reported.last == 1)
        #expect(zip(reported, reported.dropFirst()).allSatisfy { $0 < $1 })
        // Throttled to 0.5 % steps, not one call per decoded chunk.
        #expect(reported.count <= 201)

        await #expect(throws: CancellationError.self) {
            _ = try await AudioDecoder.decode(url: url, isCancelled: { true })
        }
    }

    @Test func throttlesProgressToHalfPercentSteps() {
        let values = Recorder()
        let throttle = ProgressThrottle(values.append)
        for step in 0...10_000 { throttle(Double(step) / 10_000) }
        throttle(1)
        // At most one report per 0.5 % step (floating-point steps can land a
        // hair short, so a few are merged with the next one).
        #expect((150...201).contains(values.all.count))
        #expect(values.all.first == 0)
        #expect(values.all.last == 1)
    }

    @Test func rejectsGarbage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
        try Data("definitely not a video".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: (any Error).self) {
            _ = try await AudioDecoder.decode(url: url)
        }
    }

    @Test func extensionListsDoNotOverlap() {
        #expect(Set(AudioDecoder.nativeExtensions).isDisjoint(with: AudioDecoder.ffmpegExtensions))
    }
}

/// Collects values passed to a `@Sendable` callback.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    @Sendable func append(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var all: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
