import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Plain-text editor for the Speak screen, backed by `NSTextView`.
///
/// Compared to SwiftUI's `TextEditor` it adds: comfortable insets, reliable focus reporting,
/// dropping text files (.txt, .md, .rtf, …) straight into the text at the drop point, and
/// undoable programmatic changes (inserting a sample can be reverted with ⌘Z).
struct SpeechTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isDropTargeted: Bool
    /// Increment to move keyboard focus into the editor.
    var focusTrigger: Int = 0
    var font: NSFont = SpeechTextEditor.defaultFont
    /// 13pt monospaced, matching `Theme.Dense.editor`.
    static let defaultFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    /// About 1.5× line height for the 13pt editor font.
    static let lineSpacing: CGFloat = 6
    static let insets = NSSize(width: 20, height: 16)
    static var textColor: NSColor { NSColor(Theme.Surface.textPrimary) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = SpeechEditorScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = DropTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = Self.textColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = Self.insets
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [.font: font, .foregroundColor: Self.textColor, .paragraphStyle: paragraph]
        textView.string = text
        textView.setAccessibilityLabel("Text to speak")

        let coordinator = context.coordinator
        textView.onFocusChange = { [weak coordinator] focused in coordinator?.setFocused(focused) }
        textView.onDropTargetChange = { [weak coordinator] targeted in coordinator?.setDropTargeted(targeted) }

        scrollView.documentView = textView
        coordinator.textView = textView
        return scrollView
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let textView = scrollView.documentView as? DropTextView {
            textView.onFocusChange = nil
            textView.onDropTargetChange = nil
            textView.delegate = nil
            textView.undoManager?.removeAllActions()
        }
        coordinator.textView = nil
        scrollView.documentView = nil
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? DropTextView else { return }
        if textView.string != text {
            context.coordinator.replaceAll(in: textView, with: text)
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SpeechTextEditor
        weak var textView: NSTextView?
        var lastFocusTrigger: Int

        init(_ parent: SpeechTextEditor) {
            self.parent = parent
            self.lastFocusTrigger = parent.focusTrigger
        }

        /// True while an outside change is being applied, so it isn't echoed back mid-update.
        private var isApplyingExternalChange = false

        func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalChange, let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        /// Replaces the whole text through the text system so the change lands on the undo stack
        /// (setting `string` directly would leave stale undo ranges behind). The caret moves to the end.
        func replaceAll(in textView: NSTextView, with newText: String) {
            let range = NSRange(location: 0, length: (textView.string as NSString).length)
            isApplyingExternalChange = true
            defer { isApplyingExternalChange = false }
            if textView.shouldChangeText(in: range, replacementString: newText) {
                textView.replaceCharacters(in: range, with: newText)
                textView.didChangeText()
                textView.undoManager?.setActionName("Replace Text")
            } else {
                textView.string = newText
            }
            textView.setSelectedRange(NSRange(location: (newText as NSString).length, length: 0))
        }

        func setFocused(_ focused: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isFocused != focused else { return }
                self.parent.isFocused = focused
            }
        }

        func setDropTargeted(_ targeted: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isDropTargeted != targeted else { return }
                self.parent.isDropTargeted = targeted
            }
        }
    }
}

/// Keep wrapping tied to the viewport, including after SwiftUI resizes the editor.
final class SpeechEditorScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard let textView = documentView as? NSTextView else { return }
        let width = contentSize.width
        if textView.frame.width != width {
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        }
        let containerWidth = max(0, width - 2 * textView.textContainerInset.width)
        if textView.textContainer?.containerSize.width != containerWidth {
            textView.textContainer?.containerSize = NSSize(
                width: containerWidth, height: CGFloat.greatestFiniteMagnitude
            )
        }
    }
}

// MARK: - Text view with file drops

/// `NSTextView` that reports focus changes and imports dropped text files.
final class DropTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?
    var onDropTargetChange: ((Bool) -> Void)?

    /// Files larger than this are rejected (TTS input is capped at 100k characters anyway).
    private static let maxFileBytes = 4 * 1024 * 1024

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        if !types.contains(.fileURL) { types.append(.fileURL) }
        return types
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if textFileURL(from: sender) != nil {
            onDropTargetChange?(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if textFileURL(from: sender) != nil { return .copy }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropTargetChange?(false)
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDropTargetChange?(false)
        super.draggingEnded(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = textFileURL(from: sender) else { return super.performDragOperation(sender) }
        onDropTargetChange?(false)
        guard let content = Self.readText(from: url), !content.isEmpty else {
            NSSound.beep()
            return false
        }
        let point = convert(sender.draggingLocation, from: nil)
        let location = string.isEmpty ? 0 : characterIndexForInsertion(at: point)
        let range = NSRange(location: min(location, (string as NSString).length), length: 0)
        window?.makeFirstResponder(self)
        insertText(content, replacementRange: range)
        return true
    }

    private func textFileURL(from sender: NSDraggingInfo) -> URL? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        else { return nil }
        return urls.first(where: Self.isTextFile)
    }

    static func isTextFile(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension) else { return false }
        // `.text` covers plain text (incl. Markdown), RTF and HTML.
        return type.conforms(to: .text) || type.conforms(to: .rtfd)
    }

    /// Reads plain text out of a text-like file (plain text in any encoding, RTF, Markdown, HTML).
    static func readText(from url: URL) -> String? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= maxFileBytes else { return nil }
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        if let type, type.conforms(to: .rtf) || type.conforms(to: .rtfd) || type.conforms(to: .html) {
            if let attributed = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
                return attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        var encoding = String.Encoding.utf8
        if let text = try? String(contentsOf: url, usedEncoding: &encoding) {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (try? String(contentsOf: url, encoding: .isoLatin1))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
