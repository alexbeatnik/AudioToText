import AppKit
import SwiftUI

/// The transcript editor. A plain SwiftUI `TextEditor` can't be used here:
/// its NSTextView accepts file drops itself and would paste the file's path
/// into the text, which hides drag-and-drop over most of the window.
struct TranscriptTextView: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    /// Scroll to the newest line as text streams in.
    var followsEnd: Bool
    var fontSize: CGFloat
    var onDropTargeted: (Bool) -> Void
    var onDropFiles: ([URL]) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, fontSize: fontSize)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = MediaDropTextView()
        textView.delegate = context.coordinator
        textView.textStorage?.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = NSSize(width: 18, height: 16)
        textView.drawsBackground = false
        textView.textColor = .textColor
        let style = TranscriptStyle(size: fontSize)
        textView.font = style.font
        textView.defaultParagraphStyle = TranscriptStyle.paragraphStyle
        textView.typingAttributes = style.attributes

        // Standard recipe for a vertically scrolling, width-tracking text view.
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        TranscriptFinder.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MediaDropTextView else { return }
        let coordinator = context.coordinator
        coordinator.text = $text
        textView.onDropTargeted = onDropTargeted
        textView.onDropFiles = onDropFiles
        textView.isEditable = isEditable
        textView.isSelectable = true
        guard let storage = textView.textStorage else { return }

        if coordinator.style.size != fontSize {
            coordinator.style = TranscriptStyle(size: fontSize)
            textView.font = coordinator.style.font
            textView.typingAttributes = coordinator.style.attributes
            // One batch, so a long transcript is laid out once, not per line.
            storage.beginEditing()
            TimestampStyler.style(storage, in: NSRange(location: 0, length: storage.length), with: coordinator.style)
            storage.endEditing()
        }

        guard textView.string != text else { return }
        let current = textView.string
        let attributes = coordinator.style.attributes
        // Streaming only ever appends, so add just the new lines instead of
        // re-laying out (and restyling) an hours-long transcript each time.
        if !current.isEmpty, text.hasPrefix(current) {
            let suffix = String(text[current.endIndex...])
            storage.append(NSAttributedString(string: suffix, attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
            // Undo steps recorded against the old text point at ranges that
            // no longer exist; replaying them would corrupt the new text.
            textView.undoManager?.removeAllActions()
            // So would the find bar's matches, and its highlight would stay
            // floating over the new text.
            if scrollView.isFindBarVisible {
                TranscriptFinder.perform(.hideFindInterface, in: textView)
            }
        }
        if followsEnd {
            textView.scrollToEndOfDocument(nil)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var text: Binding<String>
        var style: TranscriptStyle

        init(text: Binding<String>, fontSize: CGFloat) {
            self.text = text
            self.style = TranscriptStyle(size: fontSize)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }

        // Restyles only the paragraphs touched by an edit, which covers typing,
        // streaming appends and full replacements alike.
        func textStorage(
            _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange, changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            let string = textStorage.string as NSString
            let range = string.paragraphRange(for: editedRange)
            TimestampStyler.style(textStorage, in: range, with: style)
        }
    }
}

/// Fonts and spacing for one text size (View → Bigger/Smaller Text).
struct TranscriptStyle {
    let size: CGFloat
    let font: NSFont
    let timestampFont: NSFont

    init(size: CGFloat) {
        self.size = size
        font = .systemFont(ofSize: size)
        timestampFont = .monospacedDigitSystemFont(ofSize: (size * 0.9).rounded(), weight: .medium)
    }

    static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 5
        return style
    }()

    var attributes: [NSAttributedString.Key: Any] {
        [.font: font, .paragraphStyle: Self.paragraphStyle, .foregroundColor: NSColor.textColor]
    }
}

/// Makes `[01:23]` prefixes read as a quiet margin: smaller monospaced digits
/// in a muted accent color, with wrapped lines indented past them.
enum TimestampStyler {
    private static let pattern = try! NSRegularExpression(pattern: #"^\[(?:\d+:)?\d{2}:\d{2}\] "#)

    static func style(_ storage: NSTextStorage, in range: NSRange, with style: TranscriptStyle) {
        let text = storage.string
        let string = text as NSString
        storage.setAttributes(style.attributes, range: range)
        string.enumerateSubstrings(in: range, options: [.byParagraphs, .substringNotRequired]) {
            _, paragraph, _, _ in
            guard let match = pattern.firstMatch(in: text, range: paragraph) else { return }
            let prefix = match.range
            let stampAttributes: [NSAttributedString.Key: Any] = [
                .font: style.timestampFont,
                .foregroundColor: NSColor.systemIndigo,
            ]
            storage.addAttributes(stampAttributes, range: prefix)
            let width = (string.substring(with: prefix) as NSString).size(withAttributes: stampAttributes).width
            let paragraphStyle = TranscriptStyle.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            paragraphStyle.headIndent = ceil(width)
            storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: paragraph)
        }
    }
}

/// Sends Edit → Find commands to the transcript wherever keyboard focus is,
/// so ⌘F works even right after clicking a picker.
@MainActor
enum TranscriptFinder {
    static weak var textView: NSTextView?

    static func perform(_ action: NSTextFinder.Action) {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        perform(action, in: textView)
    }

    static func perform(_ action: NSTextFinder.Action, in textView: NSTextView) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        textView.performTextFinderAction(sender)
    }
}

/// Hands dragged media files to the app instead of inserting their paths;
/// any other drag (e.g. text) keeps NSTextView's normal behavior.
final class MediaDropTextView: NSTextView {
    var onDropTargeted: ((Bool) -> Void)?
    var onDropFiles: (([URL]) -> Bool)?

    private func fileURLs(_ sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !fileURLs(sender).isEmpty else { return super.draggingEntered(sender) }
        onDropTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !fileURLs(sender).isEmpty else { return super.draggingUpdated(sender) }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropTargeted?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard !fileURLs(sender).isEmpty else { return super.prepareForDragOperation(sender) }
        return true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onDropTargeted?(false)
        return onDropFiles?(urls) ?? false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        onDropTargeted?(false)
        if let sender, !fileURLs(sender).isEmpty { return }
        super.concludeDragOperation(sender)
    }
}
