import AppKit

/// Undo and redo for one project's draft.
struct EditHistory {
    private static let limit = 100
    /// Edits to the same item closer together than this, such as typing or a held arrow button, undo as one step.
    private static let groupingInterval: TimeInterval = 0.8

    private(set) var undoStack: [Project] = []
    private(set) var redoStack: [Project] = []
    private var current: Project?
    private var lastEdit: (date: Date, target: Set<String>)?

    /// False once something other than this editor, such as another controller, has changed the draft.
    /// Stepping back from there would silently overwrite that change.
    func matches(_ draft: Project) -> Bool { current == nil || current == draft }

    mutating func record(from before: Project, to after: Project, at date: Date = Date()) {
        guard before != after else { return }
        if !matches(before) { self = EditHistory() }
        current = after
        // Undo inside a text field arrives as an ordinary edit back to a known state.
        if undoStack.last == after {
            redoStack.append(undoStack.removeLast())
            redoStack[redoStack.count - 1] = before
            lastEdit = nil
            return
        }
        if redoStack.last == after {
            redoStack.removeLast()
            undoStack.append(before)
            lastEdit = nil
            return
        }
        redoStack.removeAll()
        let target = Self.target(from: before, to: after)
        defer { lastEdit = target.map { (date, $0) } }
        if let target, let lastEdit, lastEdit.target == target, !undoStack.isEmpty,
           (0..<Self.groupingInterval).contains(date.timeIntervalSince(lastEdit.date)) { return }
        undoStack.append(before)
        if undoStack.count > Self.limit { undoStack.removeFirst() }
    }

    mutating func undo(from draft: Project) -> Project? {
        guard matches(draft), let previous = undoStack.popLast() else { return nil }
        redoStack.append(draft)
        current = previous
        lastEdit = nil
        return previous
    }

    mutating func redo(from draft: Project) -> Project? {
        guard matches(draft), let next = redoStack.popLast() else { return nil }
        undoStack.append(draft)
        current = next
        lastEdit = nil
        return next
    }

    /// Names the items whose settings changed, or nil when items were added, removed or reordered.
    private static func target(from before: Project, to after: Project) -> Set<String>? {
        guard before.pages.map(\.id) == after.pages.map(\.id),
              before.playlist.items == after.playlist.items else { return nil }
        var result = Set<String>()
        if before.name != after.name { result.insert("name") }
        if before.layout != after.layout { result.insert("layout") }
        if before.playlist != after.playlist { result.insert("playlist") }
        for (old, new) in zip(before.pages, after.pages) where old != new {
            guard old.allLayerIDs == new.allLayerIDs else { return nil }
            var strippedOld = old, strippedNew = new
            strippedOld.layers = []
            strippedNew.layers = []
            if strippedOld != strippedNew { result.insert("page \(new.id)") }
            for id in new.allLayerIDs {
                guard var a = old.layer(id), var b = new.layer(id) else { return nil }
                a.children = []
                b.children = []
                if a.frame != b.frame { result.insert("frame \(id)") }
                b.frame = a.frame
                if a != b { result.insert("style \(id)") }
            }
        }
        return result
    }
}

/// Sends ⌘Z to the text being typed first, and otherwise to the project.
@MainActor
enum UndoCommand {
    static func perform(redo: Bool, in workspace: Workspace, window: NSWindow?) {
        if let text = window?.firstResponder as? NSTextView {
            guard !text.hasMarkedText() else { return }
            if let manager = text.undoManager, redo ? manager.canRedo : manager.canUndo {
                if redo { manager.redo() } else { manager.undo() }
                // The text view restores its text without announcing it, which would leave the project behind.
                text.didChangeText()
                return
            }
        }
        guard window?.sheetParent == nil, !(window is NSSavePanel) else { return }
        // Commit pending typing, then drop its text history: it would no longer match the restored text.
        if window?.firstResponder is NSText { window?.makeFirstResponder(nil) }
        window?.undoManager?.removeAllActions()
        if redo { workspace.redo() } else { workspace.undo() }
    }
}
