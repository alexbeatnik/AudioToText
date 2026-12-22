import AVFoundation
import Foundation

public enum AudioDecoderError: LocalizedError {
    case noAudioTrack
    case unsupportedFormat(ext: String, underlying: String)
    case readFailed(String)
    case ffmpegFailed(String)
    case empty

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            "The file has no audio track."
        case .unsupportedFormat(let ext, let underlying):
            "macOS can't decode .\(ext) files (\(underlying)), and this build has no ffmpeg to fall back on. "
                + "Convert the file to mp4, m4a, mp3 or wav."
        case .readFailed(let message):
            "Failed to read audio: \(message)"
        case .ffmpegFailed(let message):
            "ffmpeg failed to decode the file:\n\(message)"
        case .empty:
            "The file contains no audio samples."
        }
    }
}

/// Turns any audio or video file into what whisper expects: 16 kHz mono
/// Float32 PCM in memory. AVFoundation handles everything macOS can play; the
/// decode-only ffmpeg bundled with the app handles containers macOS can't open
/// (mkv, webm, avi, wma…).
public enum AudioDecoder {
    /// Must match WHISPER_SAMPLE_RATE.
    public static let sampleRate = 16_000

    /// Decoded by macOS itself — no extra software needed.
    public static let nativeExtensions: [String] = [
        "wav", "aif", "aiff", "aifc", "caf", "mp3", "m4a", "m4b", "aac", "flac", "ogg", "oga", "opus",
        "mp4", "m4v", "mov", "3gp", "3g2",
    ]

    /// Read with the bundled ffmpeg (or, in development builds, one installed
    /// on the machine).
    public static let ffmpegExtensions: [String] = [
        "mkv", "mka", "webm", "avi", "wma", "wmv", "asf", "flv", "mpg", "mpeg", "ts", "mts", "m2ts", "ogv",
        "ac3", "ape", "wv",
    ]

    public static var allExtensions: [String] { nativeExtensions + ffmpegExtensions }

    /// - Parameters:
    ///   - track: which audio track to read; nil picks the file's default.
    ///   - leadingSilence: seconds of silence to put before the audio, written
    ///     into the same buffer so callers that need padding avoid a second copy.
    ///   - progress: fraction of the file decoded so far, 0…1.
    ///   - isCancelled: polled between chunks; throws `CancellationError` when it returns true.
    public static func decode(
        url: URL,
        track: Int? = nil,
        leadingSilence: TimeInterval = 0,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> [Float] {
        let padding = Int(max(0, leadingSilence) * Double(sampleRate))
        let report = ProgressThrottle(progress)
        let samples: [Float]
        do {
            samples = try await decodeWithAVFoundation(
                url: url, track: track, padding: padding, progress: report.callAsFunction, isCancelled: isCancelled)
        } catch let error as OpenError {
            guard let ffmpeg = findFFmpeg() else {
                if error.foundNoAudio { throw AudioDecoderError.noAudioTrack }
                throw AudioDecoderError.unsupportedFormat(
                    ext: url.pathExtension.lowercased(), underlying: error.message)
            }
            let info = probeWithFFmpeg(url: url, ffmpeg: ffmpeg)
            if error.foundNoAudio && info.audioTracks.isEmpty { throw AudioDecoderError.noAudioTrack }
            samples = try decodeWithFFmpeg(
                url: url, ffmpeg: ffmpeg, track: track ?? AudioTrack.preferred(in: info.audioTracks)?.index,
                duration: info.duration, padding: padding, progress: report.callAsFunction, isCancelled: isCancelled)
        }
        guard samples.count > padding else { throw AudioDecoderError.empty }
        report(1)
        return samples
    }

    /// Duration of the media in seconds, or nil when it can't be determined.
    public static func duration(of url: URL) async -> TimeInterval? {
        await probe(url).duration
    }

    /// Duration and audio tracks, from AVFoundation or, for containers macOS
    /// can't open, from ffmpeg. Never throws: an unreadable file just yields
    /// no information, and decoding reports the real error later.
    public static func probe(_ url: URL) async -> MediaInfo {
        let asset = AVURLAsset(url: url)
        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
            let duration = (try? await asset.load(.duration)).flatMap { $0.isNumeric ? $0.seconds : nil }
            // AVFoundation sometimes opens a container yet sees none of its
            // audio (an unusual codec in a .ts, say); ffmpeg may know better.
            if tracks.isEmpty, let ffmpeg = findFFmpeg() {
                let info = probeWithFFmpeg(url: url, ffmpeg: ffmpeg)
                return info.audioTracks.isEmpty ? MediaInfo(duration: duration) : info
            }
            var audioTracks: [AudioTrack] = []
            for (index, track) in tracks.enumerated() {
                audioTracks.append(await describe(track, index: index))
            }
            // Mark the first enabled track as the default; QuickTime files
            // enable exactly one track per alternate group.
            if let first = audioTracks.firstIndex(where: \.isDefault) {
                for i in audioTracks.indices where i != first { audioTracks[i].isDefault = false }
            }
            return MediaInfo(duration: duration, audioTracks: audioTracks)
        }
        guard let ffmpeg = findFFmpeg() else { return MediaInfo() }
        return probeWithFFmpeg(url: url, ffmpeg: ffmpeg)
    }

    private static func describe(_ track: AVAssetTrack, index: Int) async -> AudioTrack {
        let language = try? await track.load(.languageCode)
        let enabled = (try? await track.load(.isEnabled)) ?? false
        var title: String?
        if let metadata = try? await track.load(.commonMetadata),
            let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
                .first
        {
            title = try? await item.load(.stringValue)
        }
        var codec: String?
        var channels: Int?
        if let format = try? await track.load(.formatDescriptions).first,
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        {
            codec = codecName(asbd.mFormatID)
            channels = asbd.mChannelsPerFrame > 0 ? Int(asbd.mChannelsPerFrame) : nil
        }
        return AudioTrack(
            index: index, language: language, title: title, codec: codec, channels: channels, isDefault: enabled)
    }

    private static func codecName(_ id: AudioFormatID) -> String? {
        switch id {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD:
            "aac"
        case kAudioFormatMPEGLayer3: "mp3"
        case kAudioFormatMPEGLayer2: "mp2"
        case kAudioFormatMPEGLayer1: "mp1"
        case kAudioFormatAC3: "ac3"
        case kAudioFormatEnhancedAC3: "eac3"
        case kAudioFormatAppleLossless: "alac"
        case kAudioFormatFLAC: "flac"
        case kAudioFormatOpus: "opus"
        case kAudioFormatLinearPCM: "pcm"
        default: nil
        }
    }

    // MARK: - AVFoundation

    /// Raised when AVFoundation cannot open the container at all, or opens it
    /// but sees no audio, as opposed to failing halfway through. Only these
    /// are worth an ffmpeg retry.
    private struct OpenError: Error {
        let message: String
        var foundNoAudio = false
    }

    private static func decodeWithAVFoundation(
        url: URL,
        track trackIndex: Int?,
        padding: Int,
        progress: @escaping @Sendable (Double) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        let duration: CMTime
        let reader: AVAssetReader
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
            duration = try await asset.load(.duration)
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw OpenError(message: error.localizedDescription)
        }
        guard !tracks.isEmpty else { throw OpenError(message: "no audio track", foundNoAudio: true) }
        // One track only: videos often carry several (dubs, commentary) and
        // mixing them would garble the speech.
        let track: AVAssetTrack
        if let trackIndex {
            guard tracks.indices.contains(trackIndex) else { throw AudioDecoderError.noAudioTrack }
            track = tracks[trackIndex]
        } else {
            var enabled: AVAssetTrack?
            for candidate in tracks where (try? await candidate.load(.isEnabled)) == true {
                enabled = candidate
                break
            }
            track = enabled ?? tracks[0]
        }

        let output = AVAssetReaderAudioMixOutput(
            audioTracks: [track],
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw OpenError(message: "unsupported audio track") }
        reader.add(output)
        guard reader.startReading() else {
            throw OpenError(message: reader.error?.localizedDescription ?? "cannot start reading")
        }

        let totalSeconds = duration.isNumeric ? duration.seconds : 0
        var samples = [Float](repeating: 0, count: padding)
        if totalSeconds > 0 {
            samples.reserveCapacity(padding + Int(totalSeconds * Double(sampleRate)) + sampleRate)
        }

        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(block)
            let count = byteCount / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let offset = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            let status = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                    destination: raw.baseAddress! + offset * MemoryLayout<Float>.size)
            }
            guard status == kCMBlockBufferNoErr else {
                throw AudioDecoderError.readFailed("CoreMedia error \(status)")
            }
            if totalSeconds > 0 {
                progress(min(1, Double(samples.count - padding) / Double(sampleRate) / totalSeconds))
            }
        }

        switch reader.status {
        case .completed:
            return samples
        case .cancelled:
            throw CancellationError()
        default:
            throw AudioDecoderError.readFailed(reader.error?.localizedDescription ?? "unknown error")
        }
    }

    // MARK: - ffmpeg fallback

    /// A copy shipped inside the app wins; otherwise the usual Homebrew and
    /// MacPorts locations are checked explicitly, because apps launched from
    /// Finder don't inherit the shell PATH.
    public static func findFFmpeg() -> URL? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "ffmpeg"),
            FileManager.default.isExecutableFile(atPath: bundled.path)
        {
            return bundled
        }
        var candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/ffmpeg" }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// `ffmpeg -i` without an output prints the stream list to stderr and
    /// exits with an error, which is expected here.
    private static func probeWithFFmpeg(url: URL, ffmpeg: URL) -> MediaInfo {
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-hide_banner", "-i", url.path]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return MediaInfo() }
        let data = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return FFmpegProbeParser.mediaInfo(from: String(decoding: data, as: UTF8.self))
    }

    private static func decodeWithFFmpeg(
        url: URL, ffmpeg: URL, track: Int?, duration: TimeInterval?, padding: Int,
        progress: @escaping @Sendable (Double) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [Float] {
        let process = Process()
        process.executableURL = ffmpeg
        // Raw little-endian float PCM on stdout: no temp files, nothing written
        // next to the user's source file.
        process.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-i", url.path,
            "-map", "0:a:\(track ?? 0)",
            "-vn", "-sn", "-dn", "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "-",
        ]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        // stderr is drained concurrently so a chatty ffmpeg can't fill the
        // pipe buffer and deadlock while we block on stdout.
        let errorData = LockedData()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            errorData.append(handle.availableData)
        }
        defer { stderr.fileHandleForReading.readabilityHandler = nil }

        do {
            try process.run()
        } catch {
            throw AudioDecoderError.ffmpegFailed(error.localizedDescription)
        }

        // Chunks go straight into the sample array, so a feature-length film
        // never sits in memory twice (as bytes and as floats).
        var samples = [Float](repeating: 0, count: padding)
        let expected = Int((duration ?? 0) * Double(sampleRate))
        if expected > 0 { samples.reserveCapacity(padding + expected + sampleRate) }
        var carry = Data()
        let reader = stdout.fileHandleForReading
        while true {
            if isCancelled() {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            var chunk = reader.availableData
            if chunk.isEmpty { break }
            if !carry.isEmpty {
                chunk = carry + chunk
                carry.removeAll()
            }
            let whole = chunk.count / MemoryLayout<Float>.size * MemoryLayout<Float>.size
            if whole < chunk.count { carry = chunk.subdata(in: whole..<chunk.count) }
            let offset = samples.count
            samples.append(contentsOf: repeatElement(0, count: whole / MemoryLayout<Float>.size))
            // Byte copy rather than a typed view: Data gives no alignment guarantee.
            chunk.withUnsafeBytes { source in
                samples.withUnsafeMutableBytes { destination in
                    destination.baseAddress!.advanced(by: offset * MemoryLayout<Float>.size)
                        .copyMemory(from: source.baseAddress!, byteCount: whole)
                }
            }
            if expected > 0 { progress(min(1, Double(samples.count - padding) / Double(expected))) }
        }
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorData.value, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw AudioDecoderError.ffmpegFailed(message.isEmpty ? "exit code \(process.terminationStatus)" : message)
        }
        return samples
    }
}

/// What `AudioDecoder.probe` found out about a file.
public struct MediaInfo: Sendable {
    public var duration: TimeInterval?
    public var audioTracks: [AudioTrack]

    public init(duration: TimeInterval? = nil, audioTracks: [AudioTrack] = []) {
        self.duration = duration
        self.audioTracks = audioTracks
    }
}

/// Progress is shown on the main actor, so passing on every decoded chunk
/// (tens of thousands for a film) would flood it with updates nobody can see.
/// Only steps of at least 0.5 % get through.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    private let report: @Sendable (Double) -> Void

    init(_ report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    @Sendable func callAsFunction(_ value: Double) {
        lock.lock()
        let passes = value - last >= 0.005 || (value >= 1 && last < 1)
        if passes { last = value }
        lock.unlock()
        if passes { report(value) }
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
