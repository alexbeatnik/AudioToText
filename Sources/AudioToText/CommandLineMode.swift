import AudioToTextCore
import Foundation

/// Headless entry point: `AudioToText --transcribe <file> [options]`.
/// Prints the transcript to stdout and progress to stderr, so it can be
/// piped or scripted and used to smoke-test a build without a display.
enum CommandLineMode {
    static let usage = """
        Usage: AudioToText --transcribe <file> [options]

        Options:
          --model <path|name>   Model file or name, e.g. base (default: the built-in
                                Large v3 Turbo, or the model last used in the app)
          --language <code>     Language code (uk, en, …) or "auto" (default: the
                                track's language if the file names it, else auto)
          --track <n>           Audio track to transcribe, 1-based (default: the
                                file's default track)
          --list-tracks         List the file's audio tracks and exit
          --format <fmt>        txt, srt or vtt (default: txt)
          --timestamps          Prefix each txt line with when it was said, e.g. [01:23]
          --cpu                 Don't use the GPU (slower; for machines without Metal)
          --version             Show the app and whisper.cpp versions
          --help                Show this help

        Extra models can be added to: \(ModelLibrary.userDirectory.path)
        """

    static func run() -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") {
            print(usage)
            exit(0)
        }
        if arguments.contains("--version") {
            print("AudioToText \(AppInfo.version) (whisper.cpp \(WhisperEngine.version))")
            exit(0)
        }

        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }

        guard let input = value("--transcribe") else { fail(usage) }
        let fileURL = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { fail("File not found: \(fileURL.path)") }
        let formatName = value("--format") ?? "txt"
        guard let format = TranscriptFormat.allCases.first(where: { $0.fileExtension == formatName }) else {
            fail("Unknown format \"\(formatName)\". Use txt, srt or vtt.")
        }
        var trackIndex: Int?
        if let track = value("--track") {
            guard let number = Int(track), number >= 1 else { fail("--track expects a number starting at 1.") }
            trackIndex = number - 1
        }
        let languageArgument = value("--language")
        if let languageArgument, !WhisperLanguages.isSupported(languageArgument) {
            fail("Unknown language \"\(languageArgument)\". Use a code such as uk, en or de, or auto.")
        }
        let listTracks = arguments.contains("--list-tracks")
        let timestamps = arguments.contains("--timestamps")
        let useGPU = !arguments.contains("--cpu")

        Task.detached {
            do {
                let start = Date()
                let info = await AudioDecoder.probe(fileURL)
                if listTracks {
                    for track in info.audioTracks {
                        print("\(track.index + 1)\(track.isDefault ? "*" : " ") \(track.displayName)")
                    }
                    exit(0)
                }
                guard let modelURL = resolveModel(value("--model")) else {
                    fail("No model found. Pass --model <path to a whisper.cpp ggml .bin>.")
                }
                if let trackIndex, !info.audioTracks.isEmpty, !info.audioTracks.indices.contains(trackIndex) {
                    let count = info.audioTracks.count
                    fail("The file has \(count) audio track(s); --track \(trackIndex + 1) doesn't exist.")
                }
                let track =
                    trackIndex.flatMap { info.audioTracks.indices.contains($0) ? info.audioTracks[$0] : nil }
                    ?? AudioTrack.preferred(in: info.audioTracks)
                let options = TranscriptionOptions(language: languageArgument ?? track?.whisperLanguage ?? "auto")
                log("Decoding \(fileURL.lastPathComponent)\(track.map { " (\($0.displayName))" } ?? "")…")
                let padding = WhisperEngine.leadingPadding
                let samples = try await AudioDecoder.decode(url: fileURL, track: track?.index, leadingSilence: padding)
                log(
                    String(
                        format: "Audio: %.1f s. Language: %@. Loading %@…",
                        Double(samples.count) / Double(AudioDecoder.sampleRate) - padding, options.language,
                        modelURL.lastPathComponent))
                // The engine must be freed before exit(): ggml's Metal backend
                // asserts in its static destructor if a context is still alive.
                let result = try {
                    let engine = try WhisperEngine(modelURL: modelURL, useGPU: useGPU)
                    return try engine.transcribe(
                        samples: samples, leadingSilence: padding, options: options,
                        onProgress: { value in log("\rTranscribing… \(Int(value * 100))%", newline: false) })
                }()
                log("")
                if format == .text && timestamps {
                    print(TranscriptFormatter.timestampedText(result.segments))
                } else {
                    print(TranscriptFormatter.render(result.segments, as: format))
                }
                log(
                    String(
                        format: "Done in %.1f s (language: %@).", Date().timeIntervalSince(start),
                        result.language ?? "?"))
                exit(0)
            } catch {
                fail(error.localizedDescription)
            }
        }
        dispatchMain()
    }

    private static func resolveModel(_ argument: String?) -> URL? {
        if let argument { return ModelLibrary.resolve(argument) }
        let available = ModelLibrary.availableModels().map(\.url)
        if let saved = UserDefaults.standard.string(forKey: "model"),
            let match = available.first(where: { $0.path == saved })
        {
            return match
        }
        return available.first
    }

    private static func log(_ message: String, newline: Bool = true) {
        FileHandle.standardError.write(Data((message + (newline ? "\n" : "")).utf8))
    }

    private static func fail(_ message: String) -> Never {
        log(message)
        exit(1)
    }
}
