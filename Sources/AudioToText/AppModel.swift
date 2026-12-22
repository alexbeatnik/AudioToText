import AppKit
import AudioToTextCore
import Foundation
import Observation

/// All UI state and user actions. Lives on the main actor; heavy work
/// (decoding, model loading, whisper) runs in detached tasks and reports back.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Phase: Equatable {
        case idle
        case decoding(Double)
        case loadingModel
        case transcribing(Double)
        case finished(TimeInterval)
        case cancelled
        case failed
    }

    /// An action that would throw away unsaved work, waiting for the user
    /// to confirm it.
    enum PendingAction: Equatable {
        case open(URL)
        case retranscribe
    }

    // MARK: Input

    private(set) var fileURL: URL?
    private(set) var fileDuration: TimeInterval?
    private(set) var audioTracks: [AudioTrack] = []
    /// Index into `audioTracks`; nil until the file has been probed.
    var selectedTrack: Int? {
        didSet {
            guard selectedTrack != oldValue, let track = audioTracks.first(where: { $0.index == selectedTrack })
            else { return }
            applyLanguage(of: track)
        }
    }
    var pendingAction: PendingAction?

    // MARK: Settings (persisted)

    var modelPath: String {
        didSet { defaults.set(modelPath, forKey: Keys.model) }
    }
    /// The recognition language. Follows the selected track when the file
    /// names its language; only the user's own choice is remembered.
    var language: String {
        didSet {
            if !isFollowingTrack { defaults.set(language, forKey: Keys.language) }
        }
    }
    private var isFollowingTrack = false
    /// Prefix every line with when it was said, e.g. `[01:23]`.
    var showTimestamps: Bool {
        didSet {
            defaults.set(showTimestamps, forKey: Keys.timestamps)
            // Showing or hiding timestamps changes no words, so a saved
            // transcript stays saved.
            let wasSaved = hasTranscript && !hasUnsavedTranscript
            rerenderTranscript()
            if wasSaved { keptTranscript = transcript }
        }
    }
    /// Point size of the transcript text (View → Bigger/Smaller Text).
    private(set) var textSize: Double {
        didSet { defaults.set(textSize, forKey: Keys.textSize) }
    }
    static let defaultTextSize = 14.0
    private static let textSizes = 11.0...28.0

    // MARK: Output

    var transcript = ""
    private(set) var segments: [TranscriptSegment] = []
    private(set) var detectedLanguage: String?
    /// What the app last put in the editor; anything else is the user's edit.
    private var renderedTranscript = ""
    /// The transcript as it was last saved or copied.
    private var keptTranscript = ""

    var isTranscriptEdited: Bool { transcript != renderedTranscript }
    /// True when replacing or quitting would lose text that exists nowhere
    /// else. Recognizing a film can take most of an hour.
    var hasUnsavedTranscript: Bool { !transcript.isEmpty && transcript != keptTranscript }

    // MARK: Run state

    private(set) var phase: Phase = .idle {
        didSet {
            if case .transcribing = phase, transcribingSince == nil { transcribingSince = Date() }
            updateDockBadge()
        }
    }
    private(set) var startedAt: Date?
    private var transcribingSince: Date?
    var alert: AlertMessage?

    var isRunning: Bool {
        switch phase {
        case .decoding, .loadingModel, .transcribing: true
        default: false
        }
    }

    // MARK: Models

    private(set) var models: [WhisperModel] = []

    var selectedModelURL: URL? {
        models.first { $0.url.path == modelPath }?.url
    }

    var canTranscribe: Bool { fileURL != nil && selectedModelURL != nil && !isRunning }

    // MARK: Private

    private enum Keys {
        static let model = "model"
        static let language = "language"
        static let timestamps = "timestamps"
        static let textSize = "textSize"
    }

    private let defaults = UserDefaults.standard
    private var runTask: Task<Void, Never>?
    private var cancelFlag = CancelFlag()
    private var engine: WhisperEngine?
    private var engineRelease: Task<Void, Never>?

    private init() {
        modelPath = defaults.string(forKey: Keys.model) ?? ""
        language = defaults.string(forKey: Keys.language) ?? "uk"
        showTimestamps = defaults.object(forKey: Keys.timestamps) as? Bool ?? true
        let savedSize = defaults.double(forKey: Keys.textSize)
        textSize = Self.textSizes.contains(savedSize) ? savedSize : Self.defaultTextSize
        refreshModels()
    }

    // MARK: - Files

    func chooseFile() {
        guard !isRunning else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Audio or Video"
        panel.allowedContentTypes = MediaTypes.openPanelTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            requestOpen(url)
        }
    }

    /// Drag and drop: opens the first supported file. Returns false (so the
    /// drag animates back) when there is none or a run is in progress.
    @discardableResult
    func openDropped(_ urls: [URL]) -> Bool {
        guard !isRunning else { return false }
        guard let url = urls.first(where: MediaTypes.isSupported) else {
            if let first = urls.first {
                alert = AlertMessage(
                    title: "Unsupported File",
                    message: "AudioToText can't transcribe “\(first.lastPathComponent)”. Drop an audio or video file.")
            }
            return false
        }
        requestOpen(url)
        return true
    }

    /// Files dropped on the Dock icon or opened with "Open With". Unlike a
    /// drop on the window, there is no drag to animate back, so say why
    /// nothing happens.
    func openFromFinder(_ urls: [URL]) {
        if isRunning {
            alert = AlertMessage(
                title: "Transcription in Progress",
                message: "Wait for “\(fileURL?.lastPathComponent ?? "the current file")” to finish, or stop it, "
                    + "then open another file.")
            return
        }
        openDropped(urls)
    }

    /// Opens a file, asking first when that would discard an unsaved transcript.
    func requestOpen(_ url: URL) {
        guard !isRunning, url.standardizedFileURL != fileURL?.standardizedFileURL else { return }
        if hasUnsavedTranscript {
            pendingAction = .open(url)
        } else {
            open(url)
        }
    }

    func confirmPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .open(let url): open(url)
        case .retranscribe: startTranscription()
        }
    }

    private func open(_ url: URL) {
        guard !isRunning else { return }
        fileURL = url
        fileDuration = nil
        audioTracks = []
        selectedTrack = nil
        phase = .idle
        // The previous file's text must not linger, or it could be exported
        // under the new file's name.
        transcript = ""
        renderedTranscript = ""
        keptTranscript = ""
        segments = []
        detectedLanguage = nil
        startedAt = nil
        restoreSavedLanguage()
        Task {
            let info = await AudioDecoder.probe(url)
            guard fileURL == url else { return }
            fileDuration = info.duration
            audioTracks = info.audioTracks
            selectedTrack = AudioTrack.preferred(in: info.audioTracks)?.index
        }
    }

    func revealInFinder() {
        guard let fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    private func applyLanguage(of track: AudioTrack) {
        guard let code = track.whisperLanguage else {
            restoreSavedLanguage()
            return
        }
        isFollowingTrack = true
        language = code
        isFollowingTrack = false
    }

    private func restoreSavedLanguage() {
        let saved = defaults.string(forKey: Keys.language) ?? "uk"
        guard language != saved else { return }
        isFollowingTrack = true
        language = saved
        isFollowingTrack = false
    }

    // MARK: - Transcription

    /// Starts a run, asking first when it would replace edits that haven't
    /// been saved.
    func transcribe() {
        guard canTranscribe else { return }
        if isTranscriptEdited && hasUnsavedTranscript {
            pendingAction = .retranscribe
        } else {
            startTranscription()
        }
    }

    private func startTranscription() {
        guard !isRunning, let fileURL, let modelURL = selectedModelURL else { return }

        let options = TranscriptionOptions(language: language)
        let track = selectedTrack
        let flag = CancelFlag()
        cancelFlag = flag
        engineRelease?.cancel()
        transcript = ""
        renderedTranscript = ""
        keptTranscript = ""
        segments = []
        detectedLanguage = nil
        startedAt = Date()
        transcribingSince = nil
        phase = .decoding(0)

        // Keeps macOS from napping the app or sleeping mid-way through a long file.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Transcribing audio")

        runTask = Task {
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                scheduleEngineRelease()
            }
            do {
                let samples = try await AudioDecoder.decode(
                    url: fileURL,
                    track: track,
                    leadingSilence: WhisperEngine.leadingPadding,
                    progress: { value in Task { @MainActor in self.updateProgress(.decoding(value)) } },
                    isCancelled: flag.get)
                try flag.check()

                phase = .loadingModel
                let engine = try await loadEngine(modelURL)
                try flag.check()

                phase = .transcribing(0)
                let result = try await Task.detached(priority: .userInitiated) {
                    try engine.transcribe(
                        samples: samples,
                        leadingSilence: WhisperEngine.leadingPadding,
                        options: options,
                        onProgress: { value in Task { @MainActor in self.updateProgress(.transcribing(value)) } },
                        onSegment: { segment in
                            // DispatchQueue keeps segments in order; unstructured
                            // Tasks on the main actor don't guarantee that.
                            DispatchQueue.main.async { MainActor.assumeIsolated { self.appendLive(segment) } }
                        },
                        isCancelled: flag.get)
                }.value

                // The final list replaces the streamed preview, so the editor
                // ends up exactly in sync with what gets exported.
                segments = result.segments
                rerenderTranscript()
                detectedLanguage = result.language
                phase = .finished(elapsed)
                if !NSApp.isActive {
                    NSApp.requestUserAttention(.informationalRequest)
                }
            } catch is CancellationError {
                phase = .cancelled
            } catch {
                phase = .failed
                alert = AlertMessage(title: "Transcription Failed", message: error.localizedDescription)
            }
        }
    }

    func cancel() {
        cancelFlag.set()
        runTask?.cancel()
    }

    func stopAndWait() async {
        cancel()
        await runTask?.value
    }

    func releaseEngine() {
        engineRelease?.cancel()
        engine = nil
    }

    var elapsed: TimeInterval {
        startedAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    /// Extrapolated from recognition progress so far; nil until there is
    /// enough of it to be meaningful.
    var estimatedRemaining: TimeInterval? {
        guard case .transcribing(let progress) = phase, progress >= 0.05, progress < 1,
            let since = transcribingSince
        else { return nil }
        let spent = Date().timeIntervalSince(since)
        guard spent >= 10 else { return nil }
        return spent / progress * (1 - progress)
    }

    var wordCount: Int {
        segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }

    /// Progress arrives through unordered main-actor tasks, so a late update
    /// must neither move the run back to an earlier stage nor revive one that
    /// has ended.
    private func updateProgress(_ update: Phase) {
        switch (phase, update) {
        case (.decoding(let old), .decoding(let new)) where new > old,
            (.transcribing(let old), .transcribing(let new)) where new > old:
            phase = update
        default:
            break
        }
    }

    /// Shows how far a long run has got even when the window is hidden.
    private func updateDockBadge() {
        let label: String? =
            switch phase {
            case .transcribing(let progress): "\(Int(progress * 100))%"
            case .decoding, .loadingModel: "…"
            default: nil
            }
        if NSApp.dockTile.badgeLabel != label {
            NSApp.dockTile.badgeLabel = label
        }
    }

    private func appendLive(_ segment: TranscriptSegment) {
        guard isRunning else { return }
        segments.append(segment)
        let line =
            showTimestamps
            ? TranscriptFormatter.timestampedLine(segment, includeHours: usesHourTimestamps)
            : segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line, !line.isEmpty else { return }
        transcript += transcript.isEmpty ? line : "\n" + line
        renderedTranscript = transcript
    }

    /// Rebuilds the editor text from the recognized segments in the current
    /// display mode. Discards manual edits — the UI confirms that first.
    private func rerenderTranscript() {
        transcript =
            showTimestamps
            ? TranscriptFormatter.timestampedText(segments, includeHours: usesHourTimestamps)
            : TranscriptFormatter.plainText(segments)
        renderedTranscript = transcript
    }

    /// Decided from the file's duration, known before recognition starts, so
    /// live lines and the final text use the same format.
    private var usesHourTimestamps: Bool {
        (fileDuration ?? segments.last?.end ?? 0) >= 3600
    }

    private func loadEngine(_ modelURL: URL) async throws -> WhisperEngine {
        if let engine, engine.modelURL == modelURL { return engine }
        // Release the previous model first so two large models never sit in
        // memory at once (matters on 8 GB machines).
        engine = nil
        let loaded = try await Task.detached(priority: .userInitiated) {
            try WhisperEngine(modelURL: modelURL)
        }.value
        engine = loaded
        return loaded
    }

    /// Keeping the model loaded lets the next run start at once, but it holds
    /// on to a lot of memory. After a while without use, give it back to the
    /// rest of the Mac (matters on 8 GB machines).
    private func scheduleEngineRelease() {
        engineRelease?.cancel()
        engineRelease = Task {
            try? await Task.sleep(for: .seconds(10 * 60))
            guard !Task.isCancelled, !isRunning else { return }
            engine = nil
        }
    }

    // MARK: - Output

    func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)
        keptTranscript = transcript
    }

    /// Returns true when the file was written.
    @discardableResult
    func save(as format: TranscriptFormat) -> Bool {
        let panel = NSSavePanel()
        panel.title = format == .text ? "Save Transcript" : "Export Subtitles"
        let base = fileURL?.deletingPathExtension().lastPathComponent ?? "Transcript"
        panel.nameFieldStringValue = "\(base).\(format.fileExtension)"
        panel.allowedContentTypes = [MediaTypes.contentType(for: format)]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        // Plain text keeps the user's edits; subtitles need the timings, so
        // they are rendered from the recognized segments.
        let content = format == .text ? transcript : TranscriptFormatter.render(segments, as: format)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert = AlertMessage(title: "Couldn't Save", message: error.localizedDescription)
            return false
        }
        // Subtitles hold the recognized text, so they keep everything unless
        // the user has edited it since.
        if format == .text || !isTranscriptEdited {
            keptTranscript = transcript
        }
        return true
    }

    var hasTranscript: Bool { !transcript.isEmpty }
    var hasSegments: Bool { !segments.isEmpty && !isRunning }

    // MARK: - Quitting

    /// Asks before quitting would lose a running or unsaved transcription.
    /// Returns false to keep the app open.
    func confirmQuit() -> Bool {
        let name = fileURL?.lastPathComponent ?? "the file"
        let alert = NSAlert()
        if isRunning {
            alert.messageText = "Stop transcribing and quit?"
            alert.informativeText = "“\(name)” isn't finished. The text recognized so far will be lost."
            alert.addButton(withTitle: "Quit").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        }
        guard hasUnsavedTranscript else { return true }
        alert.messageText = "Save the transcript before quitting?"
        alert.informativeText = "The transcript of “\(name)” hasn't been saved or copied."
        alert.addButton(withTitle: "Save…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don't Save").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save(as: .text)
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    // MARK: - Text size

    func adjustTextSize(by step: Double) {
        textSize = min(max(textSize + step, Self.textSizes.lowerBound), Self.textSizes.upperBound)
    }

    func resetTextSize() {
        textSize = Self.defaultTextSize
    }

    var canEnlargeText: Bool { textSize < Self.textSizes.upperBound }
    var canShrinkText: Bool { textSize > Self.textSizes.lowerBound }

    // MARK: - Models

    func refreshModels() {
        // The pickers must not change under a running job.
        guard !isRunning else { return }
        models = ModelLibrary.availableModels()
        // Fall back to the bundled model when the saved one is gone (or on
        // first launch).
        if selectedModelURL == nil {
            modelPath = models.first?.url.path ?? ""
        }
        if let engine, !models.contains(where: { $0.url == engine.modelURL }) {
            self.engine = nil
        }
    }

    /// Optional: lets power users run another whisper.cpp model alongside the
    /// built-in one.
    func addModel() {
        let panel = NSOpenPanel()
        panel.title = "Add whisper.cpp Model"
        panel.message = "Choose a ggml .bin model file"
        panel.allowedContentTypes = [MediaTypes.modelType]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try ModelLibrary.importModel(from: url)
            refreshModels()
            modelPath = imported.path
        } catch {
            alert = AlertMessage(title: "Couldn't Add Model", message: error.localizedDescription)
        }
    }

    func revealModelsFolder() {
        try? FileManager.default.createDirectory(at: ModelLibrary.userDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ModelLibrary.userDirectory)
    }
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Thread-safe cancel switch polled by the decoder and by whisper's C callbacks,
/// which can't observe Swift task cancellation.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func set() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    @Sendable func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if get() { throw CancellationError() }
    }
}
