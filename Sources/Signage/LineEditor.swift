import AppKit
import SwiftUI

/// A multiline text field that owns what is being typed.
///
/// SwiftUI's TextEditor compares itself with its binding on every update. An update that arrives between a
/// keystroke and the project's answer restores the old text, and the insertion point falls to the end.
/// This editor is only written to when the project's text changes for a reason other than its own typing.
struct LineEditor: NSViewRepresentable {
    var value: String
    var label: String
    var change: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.delegate = context.coordinator
        text.string = value
        text.font = .preferredFont(forTextStyle: .body)
        text.textColor = .labelColor
        text.drawsBackground = false
        text.isRichText = false
        text.allowsUndo = true
        text.setAccessibilityLabel(label)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.editor = self
        guard let text = view.documentView as? NSTextView else { return }
        text.isEditable = context.environment.isEnabled
        context.coordinator.receive(value, in: text)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var editor: LineEditor
        /// The project's text as of the last update.
        private var known: String
        /// Text sent to the project that has not come back yet, oldest first.
        private var sent: [String] = []
        private let undo = UndoManager()

        fileprivate init(_ editor: LineEditor) {
            self.editor = editor
            known = editor.value
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            if let text = notification.object as? NSTextView { send(text) }
        }

        func textDidEndEditing(_ notification: Notification) {
            if let text = notification.object as? NSTextView { send(text) }
            // Once typing has ended, ⌘Z belongs to the project's own history.
            undo.removeAllActions()
        }

        private func send(_ text: NSTextView) {
            // Unconverted kana stays here, so that a live display never shows half-typed words.
            guard !text.hasMarkedText(), text.string != sent.last ?? known else { return }
            sent.append(text.string)
            if sent.count > 100 { sent.removeFirst() }
            editor.change(text.string)
        }

        fileprivate func receive(_ value: String, in text: NSTextView) {
            guard value != known, !text.hasMarkedText() else { return }
            known = value
            if let index = sent.lastIndex(of: value) {
                sent.removeFirst(index + 1)
                return
            }
            sent.removeAll()
            guard text.string != value else { return }
            let caret = min(text.selectedRange().location, value.utf16.count)
            text.string = value
            text.setSelectedRange(NSRange(location: caret, length: 0))
            undo.removeAllActions()
        }
    }
}
