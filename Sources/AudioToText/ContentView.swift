import AudioToTextCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Drag over the SwiftUI parts of the window vs. over the text view,
    /// which handles its own drops (see TranscriptTextView).
    @State private var isDropTargeted = false
    @State private var isTextDropTargeted = false

    private var isTargeted: Bool { (isDropTargeted || isTextDropTargeted) && !model.isRunning }

    var body: some View {
        @Bindable var model = model

        Group {
            if model.models.isEmpty {
                MissingModelView()
            } else if model.fileURL == nil {
                EmptyStateView(isTargeted: isTargeted)
            } else {
                VStack(spacing: 14) {
                    FileHeader()
                    TranscriptCard(
                        onDropTargeted: { isTextDropTargeted = $0 },
                        onDropFiles: { model.openDropped($0) })
                }
                .padding(16)
                .overlay {
                    if isTargeted { DropOverlay() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        // The whole window is a drop target for audio and video files.
        .dropDestination(for: URL.self) { urls, _ in
            model.openDropped(urls)
        } isTargeted: {
            isDropTargeted = $0
        }
        .toolbar { MainToolbar() }
        .navigationTitle("AudioToText")
        .alert(item: $model.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message))
        }
        .confirmationDialog(
            pendingTitle,
            isPresented: Binding(get: { model.pendingAction != nil }, set: { if !$0 { model.pendingAction = nil } })
        ) {
            Button(pendingConfirmLabel, role: .destructive) { model.confirmPendingAction() }
            Button("Cancel", role: .cancel) { model.pendingAction = nil }
        } message: {
            Text(pendingMessage)
        }
        .onAppear {
            AppDelegate.showMainWindow = { openWindow(id: "main") }
        }
        // Picks up models copied into the Models folder while the app was in
        // the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshModels()
        }
    }

    private var pendingTitle: String {
        switch model.pendingAction {
        case .open(let url): "Open “\(url.lastPathComponent)”?"
        case .retranscribe: "Transcribe again?"
        case nil: ""
        }
    }

    private var pendingConfirmLabel: String {
        switch model.pendingAction {
        case .open: "Open and Discard Transcript"
        default: "Transcribe and Discard Edits"
        }
    }

    private var pendingMessage: String {
        switch model.pendingAction {
        case .open:
            "The transcript of “\(model.fileURL?.lastPathComponent ?? "")” hasn't been saved or copied. "
                + "Opening another file replaces it."
        default:
            "Your changes to the transcript haven't been saved. A new transcription replaces them."
        }
    }
}

// MARK: - Toolbar

private struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.chooseFile()
            } label: {
                Label("Open", systemImage: "plus")
            }
            .help("Open an audio or video file (⌘O)")
            .disabled(model.isRunning)

            CopyButton()

            Menu {
                Button("Plain Text (.txt)…") { model.save(as: .text) }
                Divider()
                Button("Subtitles (.srt)…") { model.save(as: .srt) }
                    .disabled(!model.hasSegments)
                Button("WebVTT Subtitles (.vtt)…") { model.save(as: .vtt) }
                    .disabled(!model.hasSegments)
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Save the transcript or export subtitles")
            .disabled(!model.hasTranscript || model.isRunning)
        }
    }
}

/// Confirms the copy with a checkmark for a moment; otherwise nothing on
/// screen would change.
private struct CopyButton: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false

    var body: some View {
        Button {
            model.copyTranscript()
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .help("Copy the transcript (⇧⌘C)")
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .disabled(!model.hasTranscript)
    }
}

// MARK: - Empty state

private struct EmptyStateView: View {
    @Environment(AppModel.self) private var model
    let isTargeted: Bool

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Brand.gradient)
                    .frame(width: 96, height: 96)
                    .shadow(color: Brand.shadow, radius: isTargeted ? 18 : 10, y: 6)
                Image(systemName: isTargeted ? "arrow.down" : "waveform")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
            }
            .scaleEffect(isTargeted ? 1.08 : 1)

            VStack(spacing: 6) {
                Text(isTargeted ? "Drop to open" : "Drop audio or video here")
                    .font(.title2.weight(.semibold))
                Text("Speech is turned into text right on this Mac. Nothing is uploaded.")
                    .foregroundStyle(.secondary)
            }

            Button {
                model.chooseFile()
            } label: {
                Text("Choose File…")
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Text("MP3 · M4A · WAV · FLAC · OGG · MP4 · MOV · MKV · AVI and more")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(isTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.primary.opacity(0.14),
                    style: StrokeStyle(lineWidth: isTargeted ? 2 : 1.5, dash: [7, 5]))
        }
        .padding(20)
        .animation(.spring(duration: 0.3), value: isTargeted)
    }
}

private struct DropOverlay: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            Label("Drop to open", systemImage: "arrow.down.circle.fill")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
        }
        .padding(8)
        .allowsHitTesting(false)
    }
}

// MARK: - File header

private struct FileHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                FileIcon(isVideo: model.fileURL.map(MediaTypes.isVideo) ?? false)

                VStack(alignment: .leading, spacing: 3) {
                    Text(model.fileURL?.lastPathComponent ?? "")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    FileDetails()
                }

                Spacer(minLength: 12)

                TranscribeButton()
            }
            .padding(14)

            Divider()
                .padding(.horizontal, 14)

            OptionsRow()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            StatusRow()
        }
        .cardStyle()
    }
}

private struct FileIcon: View {
    let isVideo: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Brand.gradient)
            .frame(width: 46, height: 46)
            .overlay {
                Image(systemName: isVideo ? "film" : "waveform")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .shadow(color: Brand.shadow.opacity(0.6), radius: 4, y: 2)
    }
}

private struct FileDetails: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // The duration is its own label so a long folder path, truncated
        // from the left, can never hide it.
        HStack(spacing: 0) {
            if let duration = model.fileDuration {
                Text("\(Format.duration(duration))  ·  ")
                    .monospacedDigit()
                    .fixedSize()
            }
            if let url = model.fileURL {
                Button {
                    model.revealInFinder()
                } label: {
                    Text(Format.folder(of: url))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .buttonStyle(.plain)
                .help("Show in Finder")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private struct TranscribeButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isRunning {
            Button {
                model.cancel()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .frame(minWidth: 96)
            }
            .controlSize(.large)
        } else {
            Button {
                model.transcribe()
            } label: {
                Label(model.hasSegments ? "Transcribe Again" : "Transcribe", systemImage: "waveform")
                    .frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canTranscribe)
        }
    }
}

private struct OptionsRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        HStack(spacing: 18) {
            if model.audioTracks.count > 1 {
                Picker("Audio", selection: $model.selectedTrack) {
                    ForEach(model.audioTracks) { track in
                        Text(track.displayName).tag(Optional(track.index))
                    }
                }
                .help("Films often carry several dubs. Pick the one to transcribe.")
                .frame(maxWidth: 300)
            }

            Picker("Language", selection: $model.language) {
                Text(WhisperLanguage.auto.name).tag(WhisperLanguage.auto.code)
                Divider()
                ForEach(WhisperLanguages.common) { language in
                    Text(language.name).tag(language.code)
                }
                Divider()
                ForEach(WhisperLanguages.others) { language in
                    Text(language.name).tag(language.code)
                }
            }
            .frame(maxWidth: 210)

            // The built-in model is all most people need; the picker only
            // appears once someone adds another model.
            if model.models.count > 1 {
                Picker("Model", selection: $model.modelPath) {
                    ForEach(model.models) { item in
                        Text(item.isBundled ? "\(item.name) (built-in)" : item.name).tag(item.url.path)
                    }
                }
                .frame(maxWidth: 220)
            }

            Spacer(minLength: 0)

            TimestampsToggle()
        }
        .controlSize(.regular)
        .disabled(model.isRunning)
    }
}

/// Switching timestamps rebuilds the text from the recognized segments, so
/// manual edits would be lost; ask first when there are any.
private struct TimestampsToggle: View {
    @Environment(AppModel.self) private var model
    @State private var pendingValue: Bool?

    var body: some View {
        Toggle(
            "Timestamps",
            isOn: Binding(
                get: { model.showTimestamps },
                set: { newValue in
                    if model.isTranscriptEdited {
                        pendingValue = newValue
                    } else {
                        model.showTimestamps = newValue
                    }
                })
        )
        .toggleStyle(.switch)
        .controlSize(.small)
        .help("Show when each line was said, e.g. [01:23]")
        .confirmationDialog(
            "Discard your edits?",
            isPresented: Binding(get: { pendingValue != nil }, set: { if !$0 { pendingValue = nil } })
        ) {
            Button("Discard Edits", role: .destructive) {
                if let pendingValue { model.showTimestamps = pendingValue }
                pendingValue = nil
            }
            Button("Cancel", role: .cancel) { pendingValue = nil }
        } message: {
            Text("Turning timestamps on or off rebuilds the text from the recognized speech and replaces your changes.")
        }
    }
}

/// Progress while running, a summary when done; nothing before the first run.
private struct StatusRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .decoding, .loadingModel, .transcribing:
            RunProgress()
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
        case .finished(let elapsed):
            summary(
                icon: "checkmark.circle.fill", tint: .green,
                text: finishedText(elapsed))
        case .cancelled:
            summary(icon: "stop.circle.fill", tint: .secondary, text: "Stopped. The text so far is kept.")
        case .failed:
            summary(icon: "exclamationmark.triangle.fill", tint: .orange, text: "Transcription failed")
        }
    }

    private func summary(icon: String, tint: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func finishedText(_ elapsed: TimeInterval) -> String {
        var parts = ["Done in \(Format.elapsed(elapsed))"]
        if let language = model.detectedLanguage {
            parts.append(WhisperLanguages.name(for: language))
        }
        parts.append("\(model.wordCount.formatted()) words")
        return parts.joined(separator: "  ·  ")
    }
}

private struct RunProgress: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title)
                    Spacer()
                    Text(detail)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)

                if let value = fraction {
                    ProgressView(value: value)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
        .progressViewStyle(.linear)
        .tint(Brand.accent)
    }

    private var fraction: Double? {
        switch model.phase {
        case .decoding(let value), .transcribing(let value): value
        default: nil
        }
    }

    private var title: String {
        switch model.phase {
        case .decoding(let value): "Reading audio… \(Int(value * 100))%"
        case .transcribing(let value): "Transcribing… \(Int(value * 100))%"
        // macOS compiles whisper's GPU kernels on first use and caches them,
        // so only the first run after an install or update is slow.
        default: "Loading the speech model… The first run after installing can take a minute."
        }
    }

    private var detail: String {
        var text = Format.elapsed(model.elapsed)
        if let remaining = model.estimatedRemaining {
            text = "about \(Format.remaining(remaining)) left  ·  " + text
        }
        return text
    }
}

// MARK: - Transcript

private struct TranscriptCard: View {
    @Environment(AppModel.self) private var model
    let onDropTargeted: (Bool) -> Void
    let onDropFiles: ([URL]) -> Bool

    var body: some View {
        @Bindable var model = model

        // Read-only while whisper streams text in: edits would be overwritten
        // by the final result anyway.
        TranscriptTextView(
            text: $model.transcript,
            isEditable: !model.isRunning,
            followsEnd: model.isRunning,
            fontSize: model.textSize,
            onDropTargeted: onDropTargeted,
            onDropFiles: onDropFiles
        )
        .overlay {
            if model.transcript.isEmpty {
                TranscriptPlaceholder()
                    .allowsHitTesting(false)
            }
        }
        .cardStyle()
    }
}

private struct TranscriptPlaceholder: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: model.isRunning ? "ellipsis.bubble" : "text.alignleft")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
                .symbolEffect(.pulse, isActive: model.isRunning)
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    private var title: String {
        if model.isRunning { return "Listening…" }
        switch model.phase {
        case .cancelled: return "Stopped before any speech was recognized"
        case .finished: return "No speech found"
        default: return "The transcript will appear here"
        }
    }

    private var subtitle: String {
        if model.isRunning { return "Text appears line by line as it is recognized." }
        return "Press Transcribe or ⌘R to start."
    }
}

// MARK: - Missing model

/// Only reachable in a development build without a bundled model (release
/// builds always ship one).
private struct MissingModelView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("No speech model found")
                .font(.title3.weight(.semibold))
            Text("This build doesn't include a model. Build the app with `make app`, or add a whisper.cpp .bin file.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            Button("Add Model File…") { model.addModel() }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Style

/// The app icon's colors, reused so the window feels like the same product.
enum Brand {
    static let indigo = Color(red: 0.36, green: 0.30, blue: 0.95)
    static let blue = Color(red: 0.10, green: 0.62, blue: 0.95)
    static let accent = Color(red: 0.24, green: 0.45, blue: 0.95)
    static let shadow = indigo.opacity(0.35)
    static let gradient = LinearGradient(colors: [indigo, blue], startPoint: .topLeading, endPoint: .bottomTrailing)
}

private struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            }
            .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
    }
}

extension View {
    fileprivate func cardStyle() -> some View { modifier(CardStyle()) }
}

// MARK: - Formatting

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// The folder a file is in, with the home folder shortened to `~`.
    static func folder(of url: URL) -> String {
        let folder = url.deletingLastPathComponent().path
        let home = NSHomeDirectory()
        if folder == home { return "~" }
        if folder.hasPrefix(home + "/") { return "~" + folder.dropFirst(home.count) }
        return folder
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        seconds < 60 ? String(format: "%.1f s", seconds) : duration(seconds)
    }

    /// Coarse on purpose: whisper's progress moves in 30-second windows, so
    /// anything finer would jitter.
    static func remaining(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "1 min" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%d h %02d min", minutes / 60, minutes % 60)
    }
}
