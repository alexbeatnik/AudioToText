import AppKit
import AudioToTextCore
import SwiftUI

@main
enum Main {
    static func main() {
        // `AudioToText --transcribe <file>` runs headless (scripting, CI smoke
        // tests); anything else starts the normal app.
        let headless = ["--transcribe", "--help", "--version"]
        if CommandLine.arguments.contains(where: headless.contains) {
            CommandLineMode.run()
        } else {
            AudioToTextApp.main()
        }
    }
}

enum AppInfo {
    /// From Info.plist, which scripts/build-app.sh fills in from VERSION.
    /// A plain `swift run` has no Info.plist.
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}

struct AudioToTextApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("AudioToText", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 640, minHeight: 460)
        }
        .defaultSize(width: 820, height: 620)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { model.chooseFile() }
                    .keyboardShortcut("o")
                    .disabled(model.isRunning)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Transcript…") { model.save(as: .text) }
                    .keyboardShortcut("s")
                    .disabled(!model.hasTranscript)
                Menu("Export Subtitles") {
                    Button("SubRip (.srt)…") { model.save(as: .srt) }
                    Button("WebVTT (.vtt)…") { model.save(as: .vtt) }
                }
                .disabled(!model.hasSegments)
                Divider()
                Button("Show in Finder") { model.revealInFinder() }
                    .disabled(model.fileURL == nil)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Menu("Find") {
                    Button("Find…") { TranscriptFinder.perform(.showFindInterface) }
                        .keyboardShortcut("f")
                    Button("Find Next") { TranscriptFinder.perform(.nextMatch) }
                        .keyboardShortcut("g")
                    Button("Find Previous") { TranscriptFinder.perform(.previousMatch) }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    Button("Use Selection for Find") { TranscriptFinder.perform(.setSearchString) }
                        .keyboardShortcut("e")
                }
                .disabled(!model.hasTranscript)
            }
            CommandGroup(before: .toolbar) {
                Button("Bigger Text") { model.adjustTextSize(by: 1) }
                    .keyboardShortcut("+")
                    .disabled(!model.canEnlargeText)
                Button("Smaller Text") { model.adjustTextSize(by: -1) }
                    .keyboardShortcut("-")
                    .disabled(!model.canShrinkText)
                Button("Actual Size") { model.resetTextSize() }
                    .keyboardShortcut("0")
                    .disabled(model.textSize == AppModel.defaultTextSize)
                Divider()
            }
            CommandMenu("Transcription") {
                Button("Transcribe") { model.transcribe() }
                    .keyboardShortcut("r")
                    .disabled(!model.canTranscribe)
                Button("Stop") { model.cancel() }
                    .keyboardShortcut(".")
                    .disabled(!model.isRunning)
                Divider()
                Button("Add Model File…") { model.addModel() }
                    .disabled(model.isRunning)
                Button("Show Models Folder") { model.revealModelsFolder() }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the window's content, so the window can come back after the
    /// user closes it and then cancels the quit that follows.
    @MainActor static var showMainWindow: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // ggml's Metal backend asserts in its static destructors if a whisper
    // context is still alive or still computing at exit, so quitting stops a
    // running transcription first and frees the model.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            guard model.confirmQuit() else {
                // Closing the last window also quits; when the user keeps
                // the app, bring their work back on screen.
                if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                    Self.showMainWindow?()
                }
                return .terminateCancel
            }
            guard model.isRunning else {
                model.releaseEngine()
                return .terminateNow
            }
            Task { @MainActor in
                await model.stopAndWait()
                model.releaseEngine()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    /// Files dropped on the Dock icon or opened with "Open With → AudioToText".
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            AppModel.shared.openFromFinder(urls)
        }
    }
}
