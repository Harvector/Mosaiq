import AppKit
import AVFoundation
import ImageIO
import Network
import Security
import SwiftUI
import UniformTypeIdentifiers
import Testing
@testable import Signage

@Suite(.serialized)
struct SignageTests {
    @Test
    func testPortraitLayoutWithoutGaps() {
        var layout = Layout(mode: .videoTop, padding: 0)
        #expect(layout.video?.height == 607.5)
        #expect(layout.video.map { $0.y + $0.height } == layout.bento.y)
        #expect(layout.bento.cg.maxY == 1920)
        layout.mode = .videoBottom
        #expect(layout.bento.y + layout.bento.height == layout.video?.y)
        #expect(layout.video?.cg.maxY == 1920)
        layout.mode = .bento
        #expect(layout.video == nil)
        #expect(layout.bento == Layout.canvas)
    }

    @Test
    func testDraftDecisionsAndLivePublication() throws {
        let original = Project.sample
        var document = Document(project: original)
        var edited = original
        edited.name = "Updated"
        document.edit(edited)
        #expect(document.published == original)
        #expect(document.dirty)
        #expect(throws: SignageError.self) { try document.changeMode(.live, decision: nil) }
        try document.changeMode(.live, decision: .discard)
        #expect(document.draft == original)
        document.edit(edited)
        #expect(document.published == edited)
        #expect(document.publishedRevision == document.revision)
        #expect(document.isValid)
        #expect(try JSONDecoder().decode(Document.self, from: Storage.encode(document)) == document)
    }

    @Test
    func testLayerHierarchyAndIndependentImageCoordinates() throws {
        let asset = Asset(id: String(repeating: "a", count: 64), name: "Overlay.png", kind: .image, ext: "png", bytes: 64)
        let child = Layer.image(Rect(x: 5, y: 10, width: 120, height: 180), asset: asset)
        let overlay = Layer.image(Rect(x: 45, y: 25, width: 85, height: 90), asset: asset)
        let card = Layer.card(Rect(x: 14, y: 16, width: 100, height: 100), children: [child])
        let page = Page(name: "Page", layers: [card, overlay])
        let layout = Layout(mode: .videoTop, padding: 12)
        #expect(page.isValid)
        #expect(page.canvasFrame(of: child.id, layout: layout)?.y == 645.5)
        #expect(page.canvasFrame(of: overlay.id, layout: layout) == overlay.frame)
        #expect(card.duplicated().children.first?.id != child.id)
        #expect(!(Page(name: "Invalid", layers: [.text(overlay.frame)]).isValid))
    }

    @Test
    func testRotatedImageResizeKeepsVisualAnchorAndAspect() {
        let frame = Rect(x: 860, y: 540, width: 1280, height: 640)
        let rotation = 32.0
        let corner = LayerGeometry.point(frame, x: 0, y: 0, rotation: rotation)
        let resized = LayerGeometry.resize(frame, dx: 140, dy: 152, rotation: rotation, keepAspect: true, snap: false)
        let anchored = LayerGeometry.point(resized, x: 0, y: 0, rotation: rotation)
        #expect(abs(corner.x - anchored.x) < 0.001)
        #expect(abs(corner.y - anchored.y) < 0.001)
        #expect(abs(resized.width / resized.height - 2) < 0.001)
        let point = LayerGeometry.point(frame, x: 0.98, y: 0.02, rotation: rotation)
        #expect(LayerGeometry.contains(point, in: frame, rotation: rotation))
        #expect(!frame.cg.contains(point))
    }

    @MainActor
    @Test(arguments: LayoutMode.allCases)
    func testRenderedLayersMatchEditorGeometry(mode: LayoutMode) throws {
        let asset = Asset(id: String(repeating: "a", count: 64), name: "Overlay.png", kind: .image, ext: "png", bytes: 64)
        // Distinct opacities identify the rendered layers.
        func image(_ frame: Rect, rotation: Double, opacity: Double) -> Layer {
            var item = Layer.image(frame, asset: asset)
            item.image?.rotation = rotation
            item.image?.shadow = Shade(enabled: true, y: 24)
            item.opacity = opacity
            return item
        }
        let child = image(Rect(x: 30, y: 20, width: 200, height: 90), rotation: 25, opacity: 0.5)
        var card = Layer.card(Rect(x: 40, y: 70, width: 600, height: 300),
                              style: CardStyle(shadow: Shade(enabled: true, y: 24)), children: [child])
        card.opacity = 0.75
        let overlay = image(Rect(x: 90, y: 150, width: 300, height: 120), rotation: 40, opacity: 0.25)
        let layout = Layout(mode: mode)
        let background = Ink(red: 1, green: 0, blue: 0)
        var page = Page(name: "Page", background: background, layers: [card, overlay])
        let storage = Storage(root: FileManager.default.temporaryDirectory.appendingPathComponent("SignageGeometry-\(UUID())"))
        let scale = 0.5
        let surface = SignageSurface(frame: CGRect(x: 0, y: 0, width: 1080 * scale, height: 1920 * scale))
        surface.update(layout: layout, page: page, storage: storage)
        surface.layout()
        let root = try #require(surface.layer)

        func descendants(of layer: CALayer) -> [CALayer] {
            (layer.sublayers ?? []).flatMap { [$0] + descendants(of: $0) }
        }
        func expectAligned(_ items: [Layer]) throws {
            for item in items {
                let rendered = try #require(descendants(of: root).first { $0.opacity == Float(item.opacity) })
                let frame = try #require(page.canvasFrame(of: item.id, layout: layout))
                for (x, y) in [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0)] {
                    let expected = LayerGeometry.point(frame, x: x, y: y, rotation: item.image?.rotation ?? 0)
                    let actual = root.convert(CGPoint(x: x * rendered.bounds.width, y: y * rendered.bounds.height), from: rendered)
                    #expect(abs(actual.x - expected.x * scale) < 0.01)
                    #expect(abs(actual.y - expected.y * scale) < 0.01)
                }
                // In a top-left coordinate system a positive offset casts the shadow downward.
                #expect(rendered.contentsAreFlipped())
                #expect(rendered.shadowOffset.height == 24)
            }
        }
        try expectAligned([card, child, overlay])
        #expect(root.isGeometryFlipped)

        let fill = try #require(descendants(of: root).first { $0.backgroundColor == background.cg })
        let fillRect = root.convert(fill.bounds, from: fill)
        if let video = layout.video {
            let player = try #require(descendants(of: root).first { $0 is AVPlayerLayer })
            let videoRect = root.convert(player.bounds, from: player)
            #expect(abs(videoRect.minY - video.y * scale) < 0.01)
            #expect(videoRect.intersection(fillRect).height < 0.01)
        } else {
            #expect(abs(fillRect.height - 1920 * scale) < 0.01)
        }

        // Dragging moves the rendered layer without rebuilding the page.
        let dragged = Rect(x: 200, y: 900, width: 360, height: 144)
        surface.update(layout: layout, page: page, storage: storage, placements: [overlay.id: dragged])
        page.updateLayer(overlay.id) { $0.frame = dragged }
        try expectAligned([overlay])
    }

    @Test
    func testTextRotationKeepsEqualIntervalsTogether() {
        // Late wake-ups must not shift later changes.
        for tick in 1...10_000 {
            #expect(TextRotation.step(elapsed: Double(tick) * 5 + 0.03, interval: 5) == tick)
        }
        #expect(TextRotation.step(elapsed: 4.99, interval: 5) == 0)
        #expect(TextRotation.nextChange(elapsed: 5.03, intervals: [5, 5]) == 10)
        #expect(TextRotation.nextChange(elapsed: 9.9, intervals: [5, 3]) == 10)
        #expect(TextRotation.nextChange(elapsed: 0, intervals: []) == nil)
        // Rounded deadlines such as 3 × 0.7 must advance instead of scheduling the same change again.
        for interval in [0.5, 0.7, 1.1, 3.3] {
            var elapsed = 0.0
            for tick in 1...2000 {
                elapsed = TextRotation.nextChange(elapsed: elapsed, intervals: [interval]) ?? 0
                #expect(TextRotation.step(elapsed: elapsed, interval: interval) == tick)
            }
        }
    }

    @MainActor
    @Test
    func testTextsChangeTogetherEvenAfterAnEditMidInterval() async throws {
        func style(_ name: String) -> TextStyle {
            TextStyle(lines: ["\(name)0", "\(name)1", "\(name)2"], timing: Timing(interval: 0.5, motion: .cut))
        }
        let frame = Rect(x: 0, y: 0, width: 200, height: 80)
        let card = Layer.card(Rect(x: 0, y: 0, width: 400, height: 300), children: [
            .text(frame, style: style("A")), .text(frame, style: style("B"))
        ])
        var page = Page(name: "Page", layers: [card])
        let storage = Storage(root: FileManager.default.temporaryDirectory)
        let surface = SignageSurface(frame: CGRect(x: 0, y: 0, width: 540, height: 960))
        surface.update(layout: Layout(), page: page, storage: storage, animate: true)
        defer { surface.stop() }

        func lines() -> [String] {
            func texts(_ layer: CALayer) -> [String] {
                ((layer as? CATextLayer)?.string as? NSAttributedString).map { [$0.string] } ??
                    (layer.sublayers ?? []).flatMap(texts)
            }
            return (surface.layer.map(texts) ?? []).filter { !$0.isEmpty }
        }
        #expect(lines() == ["A0", "B0"])
        try await Task.sleep(for: .milliseconds(250))
        page.layers[0].children[1].text?.color = .teal
        surface.update(layout: Layout(), page: page, storage: storage, animate: true)
        #expect(lines() == ["A0", "B0"])
        var seen = Set<String>()
        for _ in 0..<70 {
            try await Task.sleep(for: .milliseconds(20))
            let current = lines()
            #expect(Set(current.map { $0.dropFirst() }).count == 1)
            seen.formUnion(current)
        }
        #expect(seen == ["A0", "B0", "A1", "B1", "A2", "B2"])
    }

    @Test
    func testMultipleLayersCopyPasteDuplicateReorderAndDelete() throws {
        let frame = Rect(x: 10, y: 20, width: 100, height: 50)
        let asset = Asset(id: String(repeating: "a", count: 64), name: "Overlay.png", kind: .image, ext: "png", bytes: 64)
        let text = Layer.text(frame, name: "Text")
        let first = Layer.card(Rect(x: 0, y: 0, width: 300, height: 200), name: "First", children: [text])
        let second = Layer.card(Rect(x: 0, y: 400, width: 300, height: 200), name: "Second")
        var locked = Layer.image(frame, asset: asset)
        locked.locked = true
        let page = Page(name: "Page", layers: [first, second, locked])

        // A child travels with its selected card.
        #expect(page.topmost([first.id, text.id]).map(\.id) == [first.id])
        #expect(page.editable([second.id, locked.id]).map(\.id) == [second.id])

        var pasted = page
        let clip = page.clip([first.id, second.id])
        let pastedIDs = pasted.paste(clip, into: nil)
        let added = try #require(pastedIDs)
        #expect(added.count == 2)
        #expect(pasted.layers.count == 5)
        #expect(pasted.layers[3].frame.x == 16 && pasted.layers[4].frame.y == 416)
        _ = pasted.paste(clip, into: nil)
        #expect(pasted.layers[5].frame.x == 32)
        #expect(pasted.isValid)

        // Text goes into the chosen card, back to its own card, or nowhere.
        let words = page.clip([text.id])
        var target = page
        let intoSecond = target.paste(words, into: second.id)
        let copy = try #require(intoSecond?.first)
        #expect(target.parent(of: copy)?.id == second.id)
        #expect(target.layer(copy)?.frame == frame)
        let intoOriginal = target.paste(words, into: nil)
        let sibling = try #require(intoOriginal?.first)
        #expect(target.parent(of: sibling)?.id == first.id)
        #expect(target.layer(sibling)?.frame.x == 26)
        var empty = Page(name: "Empty")
        let nowhere = empty.paste(words, into: nil)
        #expect(nowhere == nil)
        #expect(empty.layers.isEmpty)

        let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { board.releaseGlobally() }
        clip.write(to: board)
        #expect(LayerClip.read(from: board) == clip)
        board.clearContents()
        board.setString("text", forType: .string)
        #expect(LayerClip.read(from: board) == nil)

        var edited = page
        let duplicates = edited.duplicate([first.id, second.id, locked.id])
        #expect(duplicates.count == 2)
        #expect(edited.layers.map(\.name) == ["First", "First のコピー", "Second", "Second のコピー", "Overlay.png"])
        #expect(edited.isValid)
        edited = page
        edited.reorder([first.id, second.id], .forward)
        #expect(edited.layers.map(\.id) == [locked.id, first.id, second.id])
        edited.reorder([first.id, second.id], .forward)
        #expect(edited.layers.map(\.id) == [locked.id, first.id, second.id])
        edited.reorder([second.id], .back)
        #expect(edited.layers.map(\.id) == [second.id, locked.id, first.id])
        edited.remove([second.id, text.id, locked.id])
        #expect(edited.layers.map(\.id) == [locked.id, first.id])
        #expect(edited.layers[1].children.isEmpty)

        var aligned = page
        aligned.align([text.id, second.id], layout: Layout(mode: .videoTop), .left)
        #expect(aligned.layer(text.id)?.frame.x == 0)
        #expect(aligned.layer(second.id)?.frame.x == 0)
    }

    @MainActor
    @Test
    func testTypingInTheMiddleOfTextKeepsTheInsertionPoint() async throws {
        final class Model: ObservableObject {
            @Published var page: Page
            init(_ page: Page) { self.page = page }
        }
        struct Host: View {
            @ObservedObject var model: Model
            var body: some View {
                let layer = model.page.layers[0]
                Inspector(project: Project(pages: [model.page]), page: model.page, layer: layer, selected: [layer.id],
                          changes: Inspector.Changes(project: { _ in }, page: { _ in },
                                                     layer: { model.page.updateLayer($0, $1) }, frame: { _, _ in }))
            }
        }
        let model = Model(Page(name: "Page", layers: [
            .text(Rect(x: 0, y: 0, width: 200, height: 80), style: TextStyle(lines: ["日本語"]))
        ]))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 340, height: 1200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(model: model))
        defer { window.close() }
        func editor() -> NSTextView? {
            func find(_ view: NSView) -> NSTextView? { view as? NSTextView ?? view.subviews.lazy.compactMap(find).first }
            window.contentView?.layoutSubtreeIfNeeded()
            return window.contentView.flatMap(find)
        }
        try await eventually("text editor") { editor() != nil }
        let text = try #require(editor())
        window.makeFirstResponder(text)
        let caret = NSRange(location: NSNotFound, length: 0)

        text.setSelectedRange(NSRange(location: 1, length: 0))
        for (index, character) in ["あ", "い", "う"].enumerated() {
            text.insertText(character, replacementRange: caret)
            try await Task.sleep(for: .milliseconds(60))
            #expect(text.selectedRange().location == 2 + index)
        }
        // Keys arriving before the view updates are all kept.
        for character in ["1", "2", "3"] { text.insertText(character, replacementRange: caret) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(text.string == "日あいう123本語")
        #expect(text.selectedRange().location == 7)
        #expect(model.page.layers[0].text?.lines == ["日あいう123本語"])

        // During playback the window also updates for other reasons, at any moment around a keystroke.
        let updates = Task {
            while !Task.isCancelled {
                model.objectWillChange.send()
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        text.setSelectedRange(NSRange(location: 1, length: 0))
        for index in 0..<60 {
            text.insertText("x", replacementRange: caret)
            try await Task.sleep(for: .milliseconds(1 + index % 9))
            #expect(text.selectedRange().location == 2 + index)
        }
        // Unconverted text is not sent to the project, so a live display does not show it.
        let sent = model.page.layers[0].text?.lines
        text.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: caret)
        try await Task.sleep(for: .milliseconds(60))
        #expect(text.hasMarkedText())
        #expect(model.page.layers[0].text?.lines == sent)
        text.insertText("漢", replacementRange: caret)
        try await Task.sleep(for: .milliseconds(60))
        #expect(text.selectedRange().location == 62)
        #expect(model.page.layers[0].text?.lines == [text.string])
        updates.cancel()

        // Undo in the text view reaches the project too.
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(storage: Storage(root: FileManager.default.temporaryDirectory.appendingPathComponent("Unused-\(suite)")),
                                  defaults: defaults, keychain: Keychain(service: suite))
        UndoCommand.perform(redo: false, in: workspace, window: window)
        try await Task.sleep(for: .milliseconds(60))
        #expect(!text.string.contains("漢"))
        #expect(model.page.layers[0].text?.lines == [text.string])

        // Undo and other controllers still replace the text.
        model.page.layers[0].text?.lines = ["別の文"]
        try await eventually("outside change") { text.string == "別の文" }
    }

    @Test
    func testHistoryGroupsTypingAndKeepsSeparateActionsApart() {
        let text = Layer.text(Rect(x: 0, y: 0, width: 200, height: 80), style: TextStyle(lines: [""]))
        let start = Project(pages: [Page(name: "Page", layers: [.card(Rect(x: 0, y: 0, width: 300, height: 200), children: [text])])])
        var history = EditHistory()
        var project = start
        let now = Date()
        func edit(at offset: TimeInterval, _ change: (inout Project) -> Void) {
            let before = project
            change(&project)
            history.record(from: before, to: project, at: now.addingTimeInterval(offset))
        }
        for (index, value) in ["a", "ab", "abc"].enumerated() {
            edit(at: Double(index) * 0.2) { $0.pages[0].updateLayer(text.id) { $0.text?.lines = [value] } }
        }
        #expect(history.undoStack == [start])
        let typed = project
        // A different target, a pause, and structural changes each start a new step.
        edit(at: 0.5) { $0.pages[0].updateLayer(text.id) { $0.frame.x = 8 } }
        edit(at: 2) { $0.pages[0].updateLayer(text.id) { $0.frame.x = 16 } }
        edit(at: 2.1) { $0.pages.append(Page(name: "Second")) }
        edit(at: 2.2) { $0.pages.append(Page(name: "Third")) }
        #expect(history.undoStack.count == 5)

        let final = project
        for _ in 0..<4 { project = history.undo(from: project) ?? project }
        #expect(project == typed)
        for _ in 0..<4 { project = history.redo(from: project) ?? project }
        #expect(project == final)
        let exhausted = history.redo(from: project)
        #expect(exhausted == nil)

        // Undo performed by a text field returns to a known state and stays redoable.
        for _ in 0..<4 { project = history.undo(from: project) ?? project }
        edit(at: 5) { $0 = start }
        #expect(history.undoStack.isEmpty)
        #expect(history.redoStack.last == typed)

        // A new edit discards redo. A change from elsewhere stops undo.
        edit(at: 9) { $0.name = "Renamed" }
        #expect(history.redoStack.isEmpty)
        var external = project
        external.name = "Changed elsewhere"
        #expect(!history.matches(external))
        let blocked = history.undo(from: external)
        #expect(blocked == nil)
        for index in 0..<150 { edit(at: Double(20 + index)) { $0.name = "Name \(index)" } }
        #expect(history.undoStack.count == 100)
    }

    @MainActor
    @Test
    func testUndoRestoresDeletionsButNeverOverwritesAnotherEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageUndo-\(UUID())")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let workspace = Workspace(storage: Storage(root: root), defaults: defaults, keychain: Keychain(service: suite))
        await workspace.load()
        let original = try #require(workspace.document)
        let card = try #require(original.draft.pages[0].layers.first)
        workspace.edit { $0.pages[0].remove([card.id]) }
        let deleted = try #require(workspace.document)
        #expect(deleted.draft != original.draft)
        workspace.undo()
        #expect(workspace.document?.draft == original.draft)
        #expect(workspace.document?.published == original.published)
        #expect((workspace.document?.revision ?? 0) > deleted.revision)
        workspace.redo()
        #expect(workspace.document?.draft == deleted.draft)

        // Rejected edits leave no step behind.
        workspace.edit { $0.layout.padding = 9999 }
        #expect(workspace.alert != nil)
        workspace.alert = nil
        workspace.undo()
        #expect(workspace.document?.draft == original.draft)

        workspace.edit { $0.name = "Mine" }
        let mine = try #require(workspace.document)
        var theirs = mine.draft
        theirs.pages[0].name = "Theirs"
        let apply = try #require(workspace.network.apply)
        try await apply(.edit(mine.id, mine.revision, theirs))
        workspace.undo()
        #expect(workspace.document?.draft == theirs)
        #expect(workspace.alert != nil)
        await workspace.flush()
    }

    @Test
    func testNumberFieldsReadTypedText() {
        #expect(NumberField.number("0.25") == 0.25)
        #expect(NumberField.number("１２") == 12)
        #expect(NumberField.number("-4") == -4)
        #expect(NumberField.number("") == nil)
        #expect(NumberField.number("-") == nil)
        #expect(NumberField.text(16384) == "16384")
        #expect(NumberField.text(0.7 * 100) == "70")
    }

    @Test
    func testNumberArrowsStepToWholeValuesWithinRange() {
        func step(_ value: Double, _ up: Bool, _ size: Double = 1, _ range: ClosedRange<Double> = 0.5...100) -> Double {
            NumberField.stepped(value, up: up, step: size, in: range)
        }
        #expect(step(5, true) == 6)
        #expect(step(5, false) == 4)
        #expect(step(1, false) == 0.5)
        #expect(step(0.5, true) == 1)
        #expect(step(26.67, true) == 27)
        #expect(step(100, true) == 100)
        #expect(step(-3, false, 1, -40...100) == -4)
        #expect(step(0.3, true, 0.1, 0...30) == 0.4)
        #expect(step(0.35, false, 0.1, 0...30) == 0.3)
    }

    @MainActor
    @Test
    func testShrunkenImagesAverageTheirPixelsAtTheDisplayedSize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try await storage.open()
        // One-pixel stripes turn into bands of black and white when pixels are skipped.
        let source = root.appendingPathComponent("stripes.png")
        try makePNG(at: source, size: 1200) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            for x in stride(from: 0, to: 1200, by: 2) { context.fill(CGRect(x: x, y: 0, width: 1, height: 1200)) }
        }
        let asset = try await storage.importMedia(source, kind: .image)
        var page = Page(name: "Page", layers: [
            .image(Rect(x: 0, y: 0, width: 170, height: 170), asset: asset),
            .card(Rect(x: 300, y: 300, width: 400, height: 400), children: [
                .image(Rect(x: 10, y: 10, width: 170, height: 170), asset: asset)
            ])
        ])
        // Without a window the surface assumes two pixels per point, so this shows one per canvas unit.
        let surface = SignageSurface(frame: CGRect(x: 0, y: 0, width: 540, height: 960))
        surface.layoutSubtreeIfNeeded()
        defer { surface.stop() }
        func images() -> [CGImage] {
            func find(_ layer: CALayer) -> [CGImage] {
                let own = layer.contents.flatMap { CFGetTypeID($0 as CFTypeRef) == CGImage.typeID ? [$0 as! CGImage] : nil } ?? []
                return own + (layer.sublayers ?? []).flatMap(find)
            }
            return surface.layer.map(find) ?? []
        }
        surface.update(layout: Layout(), page: page, storage: storage)
        try await eventually("resampled images") { images().map(\.width) == [170, 170] }
        for image in images() {
            let data = try #require(image.dataProvider?.data) as Data
            // The outermost pixels touch the image's edge and cannot average both colors.
            let row = (2..<image.width - 2).map { Int(data[image.bytesPerRow * 80 + $0 * 4]) }
            #expect(try #require(row.max()) - #require(row.min()) < 10, "\(row)")
        }

        // An edit keeps the picture on screen, and both a new frame and a new view size resample it.
        page.layers[0].frame = Rect(x: 0, y: 0, width: 300, height: 300)
        surface.update(layout: Layout(), page: page, storage: storage)
        #expect(images().count == 2)
        try await eventually("resized layer") { images().map(\.width) == [300, 170] }
        surface.setFrameSize(CGSize(width: 1080, height: 1920))
        surface.layoutSubtreeIfNeeded()
        try await eventually("resized view") { images().map(\.width) == [600, 340] }
        // Enlarging beyond the original uses all of its pixels.
        page.layers[0].frame = Rect(x: 0, y: 0, width: 1000, height: 1000)
        surface.update(layout: Layout(), page: page, storage: storage)
        try await eventually("original pixels") { images().map(\.width) == [1200, 340] }
    }

    @Test
    func testCanvasZoomKeepsThePointUnderTheCursorAndStaysInReach() {
        var viewport = CanvasViewport()
        viewport.size = CGSize(width: 600, height: 800)
        let fitted = viewport.scale
        #expect(viewport.isFitted)
        #expect(abs(viewport.origin.x - (600 - 1080 * fitted) / 2) < 0.001)
        viewport.pan(x: 50, y: 50)
        #expect(viewport.isFitted && abs(viewport.origin.y - 20) < 0.001)

        let cursor = CGPoint(x: 330, y: 420)
        let point = viewport.canvasPoint(cursor)
        for scale in [0.6, 1, 2.5, 1.2] {
            viewport.zoom(to: scale, at: cursor)
            #expect(abs(viewport.scale - scale) < 0.001)
            #expect(hypot(viewport.canvasPoint(cursor).x - point.x, viewport.canvasPoint(cursor).y - point.y) < 0.001)
        }
        viewport.zoom(to: 100, at: cursor)
        #expect(viewport.scale == CanvasViewport.maximumScale)

        // The canvas cannot be scrolled out of view, and turning back responds at once.
        viewport.pan(x: 1e6, y: 1e6)
        let corner = viewport.origin
        #expect(corner == CGPoint(x: 40, y: 40))
        viewport.pan(x: -10, y: -20)
        #expect(hypot(viewport.origin.x - 30, viewport.origin.y - 20) < 0.001)

        // A layer that is already visible does not move the view.
        let before = viewport
        viewport.reveal(CGRect(x: 0, y: 0, width: 50, height: 50))
        #expect(viewport == before)
        let layer = CGRect(x: 700, y: 1500, width: 120, height: 90)
        viewport.reveal(layer)
        let middle = viewport.canvasPoint(CGPoint(x: 300, y: 400))
        #expect(hypot(middle.x - layer.midX, middle.y - layer.midY) < 0.001)

        // Resizing the window keeps the scale and the middle.
        viewport.size = CGSize(width: 700, height: 700)
        #expect(viewport.scale == CanvasViewport.maximumScale)
        let resized = viewport.canvasPoint(CGPoint(x: 350, y: 350))
        #expect(hypot(resized.x - layer.midX, resized.y - layer.midY) < 0.001)
        viewport.zoom(to: 0.01)
        #expect(viewport.isFitted)
    }

    @MainActor
    @Test
    func testFooterChoicePersistsAndOutputCoversMenuBar() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func output() -> DisplayOutput {
            let storage = Storage(root: FileManager.default.temporaryDirectory)
            return DisplayOutput(storage: storage, playback: Playback(storage: storage), defaults: defaults)
        }
        let first = output()
        #expect(first.showsFooter)
        first.showsFooter = false
        #expect(!output().showsFooter)
        #expect(DisplayOutput.panelLevel.rawValue > NSWindow.Level.mainMenu.rawValue)
        #expect(DisplayOutput.panelLevel.rawValue > NSWindow.Level.statusBar.rawValue)
        #expect(DisplayOutput.panelLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)
    }

    @MainActor
    @Test
    func testDraftPlaysInTheEditorFromTheChosenPage() {
        let preview = DraftPreview(storage: Storage(root: FileManager.default.temporaryDirectory))
        var project = Project(pages: [Page(name: "First"), Page(name: "Second")])
        preview.update(project, epoch: 0)
        #expect(!preview.isActive)
        preview.start(project, epoch: 0, page: project.pages[1].id)
        #expect(preview.isActive)
        #expect(preview.status.page == project.pages[1].id)
        project.pages[1].name = "Edited"
        preview.update(project, epoch: 0)
        #expect(preview.status.page == project.pages[1].id)
        preview.showPage(project.pages[0].id)
        #expect(preview.status.page == project.pages[0].id)
        preview.stop()
        #expect(!preview.isActive)
        #expect(!preview.status.playing)
    }

    @Test
    func testCodeIsSingleUseLimitedAndExpires() {
        let now = Date()
        var code = PairingCode.issue(at: now)
        #expect(code.value.count == 6)
        let accepted = code.accept(code.value, at: now)
        let reused = code.accept(code.value, at: now)
        #expect(accepted)
        #expect(!reused)

        var limited = PairingCode.issue(at: now)
        for _ in 0..<5 {
            let accepted = limited.accept("wrong", at: now)
            #expect(!accepted)
        }
        let exhausted = limited.accept(limited.value, at: now)
        #expect(!exhausted)
        var expired = PairingCode.issue(at: now)
        let late = expired.accept(expired.value, at: now.addingTimeInterval(120))
        #expect(!late)
    }

    @Test
    func testProjectArchiveAcceptsSupportedExtensionsOnly() {
        let cases: [(String, Bool)] = [
            ("Project.mosaiq", true),
            ("Project.MOSAIQ", true),
            ("Project.zip", true),
            ("Project.ZIP", true),
            ("Project.signageproj", true),
            ("Project.txt", false),
            ("Project", false)
        ]
        for (name, expected) in cases {
            #expect(ProjectArchive.canOpen(URL(fileURLWithPath: "/tmp/\(name)")) == expected)
        }
    }

    @Test
    func testMosaiqProjectTypeIsDeclaredForFinder() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Tools/Info.plist"))
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try #require(object as? [String: Any])
        let exported = try #require(plist["UTExportedTypeDeclarations"] as? [[String: Any]])
        let declaration = try #require(exported.first {
            $0["UTTypeIdentifier"] as? String == ProjectArchive.projectTypeIdentifier
        })
        #expect(declaration["UTTypeDescription"] as? String == "Mosaïq プロジェクト")
        #expect((declaration["UTTypeConformsTo"] as? [String])?.contains("public.zip-archive") == true)
        #expect((declaration["UTTypeConformsTo"] as? [String])?.contains("public.content") == true)
        let icons = try #require(declaration["UTTypeIcons"] as? [String: Any])
        #expect(icons["UTTypeIconText"] as? String == "MOSAIQ")
        let tags = try #require(declaration["UTTypeTagSpecification"] as? [String: Any])
        #expect((tags["public.filename-extension"] as? [String])?.contains(ProjectArchive.projectExtension) == true)

        let documentTypes = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let documentType = try #require(documentTypes.first {
            ($0["LSItemContentTypes"] as? [String])?.contains(ProjectArchive.projectTypeIdentifier) == true
        })
        #expect(documentType["CFBundleTypeRole"] as? String == "Editor")
        #expect(documentType["LSHandlerRank"] as? String == "Owner")
    }

    @Test
    func testStorageRoundTripAndRejectsCorruptTransfers() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignageTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: test) }
        let sender = Storage(root: test.appendingPathComponent("Sender"))
        let receiver = Storage(root: test.appendingPathComponent("Receiver"))
        _ = try await sender.open()
        _ = try await receiver.open()
        let source = test.appendingPathComponent("overlay.png")
        try makePNG(at: source)
        let asset = try await sender.importMedia(source, kind: .image)
        #expect(asset.width == 16)
        #expect(sender.contains(asset))
        let data = try Data(contentsOf: #require(sender.url(for: asset)))

        let failed = try await receiver.begin(asset)
        try await receiver.append(Data(repeating: 0, count: data.count), to: failed)
        do {
            try await receiver.finish(failed)
            Issue.record("Accepted a corrupt transfer")
        } catch {
            #expect(!(receiver.contains(asset)))
        }

        let transfer = try await receiver.begin(asset)
        try await receiver.append(data, to: transfer)
        try await receiver.finish(transfer)
        #expect(receiver.contains(asset))

        var document = Document(project: .sample)
        var draft = document.draft
        draft.pages[0].layers.append(.image(Rect(x: 10, y: 10, width: 80, height: 80), asset: asset))
        document.edit(draft)
        try await sender.save(document)
        let (saved, failures) = try await sender.open()
        #expect(failures == 0)
        #expect(saved == [document])

        let package = test.appendingPathComponent("従来の案内.signageproj")
        let packageMedia = package.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: packageMedia, withIntermediateDirectories: true)
        try Storage.encode(document).write(to: package.appendingPathComponent("Project.json"))
        try data.write(to: packageMedia.appendingPathComponent(asset.filename))
        let imported = try await receiver.importProject(package)
        #expect(imported.id != document.id)
        #expect(imported.draft == document.draft)
        #expect(imported.published == document.published)
    }

    @Test(arguments: ["zip", ProjectArchive.projectExtension])
    func testSingleFileProjectArchiveRestoresLayerHierarchyAndAllMediaOnFreshInstallation(pathExtension: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageZIP-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = Storage(root: root.appendingPathComponent("Sender"))
        let receiver = Storage(root: root.appendingPathComponent("Fresh Mac"))
        _ = try await sender.open()
        let imageURL = root.appendingPathComponent("案内.png")
        let videoURL = root.appendingPathComponent("紹介.mov")
        try makePNG(at: imageURL)
        try await makeMovie(at: videoURL)
        let image = try await sender.importMedia(imageURL, kind: .image)
        let video = try await sender.importMedia(videoURL, kind: .video)
        let frame = Rect(x: 20, y: 40, width: 120, height: 80)
        let card = Layer.card(frame, children: [.image(frame, asset: image), .text(frame)])
        var project = Project(layout: Layout(mode: .videoTop), pages: [Page(name: "案内", layers: [card])],
                              playlist: Playlist(items: [Clip(asset: video)]))
        var document = Document(project: project)
        project.layout.mode = .bento
        project.playlist.items = []
        project.pages[0].layers.append(.image(frame, asset: image))
        project.pages[0].layers[0].children.append(.video(frame, asset: video))
        document.edit(project)
        let archive = root.appendingPathComponent("会場の案内.\(pathExtension)")
        try await sender.export(document, to: archive)
        try await sender.export(document, to: archive)

        let restored = try await receiver.importProject(archive)
        #expect(restored.id != document.id)
        #expect(restored.draft == document.draft)
        #expect(restored.published == document.published)
        #expect(restored.dirty)
        #expect(restored.draft.pages[0].layers[0].children.last?.video?.asset == video)
        #expect(receiver.contains(image))
        #expect(receiver.contains(video))
        #expect(try Data(contentsOf: #require(receiver.url(for: image))) == Data(contentsOf: imageURL))
        #expect(try Data(contentsOf: #require(receiver.url(for: video))) == Data(contentsOf: videoURL))
        let (saved, rejected) = try await receiver.open()
        #expect(saved == [restored])
        #expect(rejected == 0)
    }

    @MainActor
    @Test
    func testProjectDropReceivesFileURLsInDropOrder() async throws {
        let first = URL(fileURLWithPath: "/tmp/First project.zip")
        let second = URL(fileURLWithPath: "/tmp/Second project.signageproj")
        let plainText = NSItemProvider(object: "layer:identifier" as NSString)
        let firstFile = NSItemProvider(item: first as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let secondFile = NSItemProvider(item: second.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        var dropped: [URL]?
        #expect(!ProjectDrop.accept([plainText]) { _ in Issue.record("Accepted an internal layer drag") })
        #expect(ProjectDrop.accept([firstFile, plainText, secondFile]) { dropped = $0 })
        try await eventually("ZIP File URL drop") { dropped != nil }
        #expect(dropped == [first, second])
    }

    @Test(arguments: ["zip", ProjectArchive.projectExtension])
    func testSingleFileProjectArchiveMissingOrInvalidMediaDoesNotImportPartialProjects(pathExtension: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageBadZIP-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = Storage(root: root.appendingPathComponent("Sender"))
        let receiver = Storage(root: root.appendingPathComponent("Receiver"))
        _ = try await sender.open()
        let source = root.appendingPathComponent("Actual.png")
        try makePNG(at: source)
        let actual = try await sender.importMedia(source, kind: .image)
        var damaged = actual
        damaged.id = String(repeating: "0", count: 64)
        let frame = Rect(x: 20, y: 40, width: 120, height: 80)
        let document = Document(project: Project(pages: [Page(name: "Test", layers: [
            .image(frame, asset: actual), .image(frame, asset: damaged)
        ])]))
        let working = root.appendingPathComponent("Archive")
        let media = working.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Storage.encode(document).write(to: working.appendingPathComponent("Project.json"))
        try FileManager.default.copyItem(at: source, to: media.appendingPathComponent(actual.filename))

        let missing = root.appendingPathComponent("Missing.\(pathExtension)")
        try await ProjectArchive.write(contents: working, to: missing)
        await #expect(throws: SignageError.self) { try await receiver.importProject(missing) }

        let invalid = root.appendingPathComponent("Invalid.\(pathExtension)")
        try Data(repeating: 0, count: Int(damaged.bytes)).write(to: media.appendingPathComponent(damaged.filename))
        try await ProjectArchive.write(contents: working, to: invalid)
        await #expect(throws: SignageError.self) { try await receiver.importProject(invalid) }
        #expect(!receiver.contains(actual))
        let (saved, rejected) = try await receiver.open()
        #expect(saved.isEmpty)
        #expect(rejected == 0)
    }

    @MainActor
    @Test
    func testAuthoritativeEditsRejectStaleAndMissingMedia() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignageWorkspace-\(UUID())")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: test)
        }
        let workspace = Workspace(storage: Storage(root: test), defaults: defaults, keychain: Keychain(service: suite))
        await workspace.load()
        let original = try #require(workspace.local)
        let apply = try #require(workspace.network.apply)
        var first = original.draft
        first.name = "Host name"
        try await apply(.edit(original.id, original.revision, first))
        do {
            try await apply(.edit(original.id, original.revision, original.draft))
            Issue.record("Accepted a stale edit")
        } catch {
            #expect(workspace.local?.draft == first)
        }
        var missing = first
        let video = Asset(id: String(repeating: "e", count: 64), name: "Missing.mp4", kind: .video, ext: "mp4", bytes: 123)
        missing.playlist.items.append(Clip(asset: video))
        do {
            try await apply(.edit(original.id, original.revision + 1, missing))
            Issue.record("Accepted an unavailable asset")
        } catch {
            #expect(workspace.local?.draft == first)
        }
        try await apply(.publish(original.id, original.revision + 1))
        #expect(workspace.local?.published == first)
        await workspace.flush()
    }

    @MainActor
    @Test
    func testOnePageStaysAndTwoPagesRotate() async throws {
        let storage = Storage(root: FileManager.default.temporaryDirectory)
        let playback = Playback(storage: storage)
        var project = Project(pages: [Page(name: "First", timing: Timing(interval: 0.5))])
        playback.setProject(project)
        playback.setOutput("active", isActive: true)
        playback.command(.nextPage)
        #expect(playback.page?.id == project.pages[0].id)
        #expect(playback.player == nil)
        project.pages.append(Page(name: "Second", timing: Timing(interval: 2)))
        playback.setProject(project)
        try await Task.sleep(for: .milliseconds(720))
        #expect(playback.page?.id == project.pages[1].id)
        playback.setOutput("stopped", isActive: false)
        #expect(playback.page == nil)
    }

    @MainActor
    @Test
    func testDeletingLastProjectPersistsAndCannotBeUndoneByAutosave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageDeleted-\(UUID())")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let storage = Storage(root: root)
        let workspace = Workspace(storage: storage, defaults: defaults, keychain: Keychain(service: suite))
        await workspace.load()
        let initial = try #require(workspace.document)
        workspace.edit { $0.name = "Latest Draft" }
        let revised = try #require(workspace.document)
        let apply = try #require(workspace.network.apply)
        try await apply(.remove(revised.id, revised.revision))
        try await storage.save(initial)
        await workspace.flush()
        #expect(workspace.document == nil)
        #expect(workspace.projects.isEmpty)
        let folder = root.appendingPathComponent("Deleted Projects")
        let archived = try Data(contentsOf: folder.appendingPathComponent("\(revised.id.uuidString).json"))
        #expect(try JSONDecoder().decode(Document.self, from: archived) == revised)

        let reopened = Workspace(storage: Storage(root: root), defaults: defaults, keychain: Keychain(service: suite))
        await reopened.load()
        #expect(reopened.projects.isEmpty)
        reopened.newProject()
        #expect(reopened.document?.id != revised.id)
        await reopened.flush()
    }

    @MainActor
    @Test
    func testCardVideoUsesItsOwnLoopInBentoAndStopsOnPageChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageCardVideo-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try await storage.open()
        let source = root.appendingPathComponent("Animation.mov")
        try await makeMovie(at: source)
        let video = try await storage.importMedia(source, kind: .video)
        let frame = Rect(x: 0, y: 0, width: 200, height: 150)
        let child = Layer.video(frame, asset: video)
        let page = Page(name: "Loop", layers: [.card(frame, children: [child])])
        #expect(page.isValid)
        #expect(!Page(name: "Canvas", layers: [child]).isValid)
        let surface = SignageSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        let layout = Layout(mode: .bento)
        surface.update(layout: layout, page: page, storage: storage, animate: true)

        func videoLayers(in layer: CALayer) -> [AVPlayerLayer] {
            ([layer].compactMap { $0 as? AVPlayerLayer }) + (layer.sublayers ?? []).flatMap { videoLayers(in: $0) }
        }
        let rootLayer = try #require(surface.layer)
        let playerLayer = try #require(videoLayers(in: rootLayer).first(where: { $0.player != nil }))
        let player = try #require(playerLayer.player as? AVQueuePlayer)
        #expect(player.isMuted)
        #expect(playerLayer.superlayer?.superlayer?.masksToBounds == true)
        try await eventually("card video loop is queued") { player.items().count > 1 }
        surface.update(layout: layout, page: page, storage: storage, animate: true, playing: false)
        #expect(player.rate == 0)
        surface.update(layout: layout, page: Page(name: "Next"), storage: storage, animate: true)
        #expect(playerLayer.player == nil)
        #expect(player.items().isEmpty)
    }

    @Test
    func testLoopSourceDecidesWhatToTrimAndShrink() throws {
        func source(duration: Double, picture: Double, turns: Int? = 0) -> LoopSource {
            func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
            return LoopSource(asset: AVURLAsset(url: URL(fileURLWithPath: "/dev/null")), track: 1,
                              picture: CMTimeRange(start: .zero, duration: time(picture)), duration: time(duration),
                              frameDuration: time(1.0 / 30), size: CGSize(width: 1920, height: 1080), turns: turns)
        }
        // Sound that ends a little late must not freeze the picture, but music over a short clip stays whole.
        #expect(source(duration: 2.3, picture: 2).trims(muted: false))
        #expect(!source(duration: 9, picture: 2).trims(muted: false))
        #expect(source(duration: 9, picture: 2).trims(muted: true))

        let clip = source(duration: 2, picture: 2)
        #expect(clip.renderSize(covering: CGSize(width: 192, height: 192), fill: false) == CGSize(width: 192, height: 108))
        #expect(clip.renderSize(covering: CGSize(width: 192, height: 192), fill: true) == CGSize(width: 342, height: 192))
        #expect(clip.renderSize(covering: CGSize(width: 1920, height: 1080), fill: false) == nil)
        #expect(clip.renderSize(covering: .zero, fill: false) == nil)
        #expect(source(duration: 2, picture: 2, turns: nil).renderSize(covering: CGSize(width: 96, height: 96), fill: false) == nil)

        #expect(LoopSource.quarterTurns(.identity) == 0)
        #expect(LoopSource.quarterTurns(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)) == 1)
        #expect(LoopSource.quarterTurns(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)) == 2)
        #expect(LoopSource.quarterTurns(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1920)) == 3)
        #expect(LoopSource.quarterTurns(CGAffineTransform(scaleX: -1, y: 1)) == nil)
    }

    @Test
    func testShrunkVideoAveragesFineDetail() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SignageStripes-\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        // Columns repeat every eight pixels, so skipping pixels while shrinking eight times shows only one of them.
        try await makeMovie(at: url, side: 512) { x, _ in x % 8 < 4 ? 40 : 210 }
        let source = try #require(await LoopSource.load(url))
        func brightness(_ target: CGSize?) async throws -> [Int] {
            let generator = AVAssetImageGenerator(asset: source.asset)
            generator.videoComposition = source.composition(ShrinkTarget(target))
            let image = try await generator.image(at: .zero).image
            let context = try #require(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 2048,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 512, height: 512))
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            return (32..<480).map { Int(bytes[256 * 2048 + $0 * 4]) }
        }
        let original = try await brightness(nil), shrunk = try await brightness(CGSize(width: 64, height: 64))
        #expect(original.contains { $0 < 70 } && original.contains { $0 > 180 })
        #expect(shrunk.allSatisfy { (95...155).contains($0) }, "\(shrunk)")
    }

    @MainActor
    @Test
    func testNeighbouringPagesAreReadyBeforeTheyAppear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageAhead-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try await storage.open()
        let picture = root.appendingPathComponent("Picture.png"), movie = root.appendingPathComponent("Movie.mov")
        let context = try #require(CGContext(data: nil, width: 900, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 900))
        let red = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: red).representation(using: .png, properties: [:]))
        try png.write(to: picture)
        try await makeMovie(at: movie, side: 512)
        let image = Layer.image(Rect(x: 20, y: 20, width: 300, height: 300), asset: try await storage.importMedia(picture, kind: .image))
        let video = Layer.video(Rect(x: 0, y: 0, width: 100, height: 100), asset: try await storage.importMedia(movie, kind: .video))
        let next = Page(name: "Next", layers: [image, .card(Rect(x: 0, y: 400, width: 400, height: 300), children: [video])])
        var project = Project(pages: [Page(name: "First", timing: Timing(interval: 60)), next])
        project.layout.mode = .bento

        let playback = Playback(storage: storage)
        playback.setProject(project)
        playback.setOutput("test", isActive: true)
        #expect(playback.upcomingPages.map(\.id) == [next.id])

        let surface = SignageSurface(frame: CGRect(x: 0, y: 0, width: 540, height: 960))
        surface.layout()
        surface.update(layout: project.layout, page: playback.page, storage: storage, animate: true, upcoming: playback.upcomingPages)
        try await eventually("next page is ready") { surface.isReady(for: next) }
        surface.update(layout: project.layout, page: next, storage: storage, animate: true)
        func descendants(of layer: CALayer) -> [CALayer] { (layer.sublayers ?? []).flatMap { [$0] + descendants(of: $0) } }
        let layers = descendants(of: try #require(surface.layer))
        // Checked before anything can load: whatever is missing here appears late on screen.
        let shown = try #require(layers.first { $0.bounds.size == CGSize(width: 300, height: 300) })
        #expect(shown.contents != nil)
        let player = try #require(layers.compactMap { $0 as? AVPlayerLayer }.first { $0.player != nil })
        #expect(player.isReadyForDisplay)
        surface.stop()
    }

    @MainActor
    @Test
    func testPlaylistForgetsOldWarningsAndRepeatsASingleClipInPlace() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignagePlaylist-\(UUID())")
        defer { try? FileManager.default.removeItem(at: test) }
        let storage = Storage(root: test)
        _ = try await storage.open()
        let source = test.appendingPathComponent("fixture.mov")
        try await makeMovie(at: source)
        let good = Clip(asset: try await storage.importMedia(source, kind: .video))
        let missing = Clip(asset: Asset(id: String(repeating: "f", count: 64), name: "Missing.mov", kind: .video, ext: "mov", bytes: 42))
        var project = Project(playlist: Playlist(items: [missing, good], loop: false))
        project.layout.mode = .videoTop
        let playback = Playback(storage: storage)
        playback.setProject(project)
        playback.setOutput("test", isActive: true)
        #expect(playback.status.clip == good.id)
        #expect(playback.status.message?.contains("Missing.mov") == true)

        // A finished playlist keeps its last frame and still names the clip that is missing.
        let played = try #require(playback.player?.currentItem)
        try await eventually("end of the playlist") { played.status == .readyToPlay && played.currentTime() >= played.duration }
        try await Task.sleep(for: .milliseconds(200))
        #expect(playback.player?.currentItem === played)
        #expect(playback.status.message?.contains("Missing.mov") == true)

        project.playlist = Playlist(items: [good], loop: true)
        playback.setProject(project)
        #expect(playback.status.message == nil)
        let repeated = try #require(playback.player?.currentItem)
        var passes = 0
        let end = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: repeated, queue: .main) { _ in
            MainActor.assumeIsolated { passes += 1 }
        }
        defer { NotificationCenter.default.removeObserver(end) }
        try await eventually("repeat in place") { passes >= 3 }
        #expect(playback.player?.currentItem === repeated)
        playback.setOutput("stopped", isActive: false)
    }

    @MainActor
    @Test
    func testAutosaveKeepsTryingUntilTheProjectIsWritten() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignageSave-\(UUID())")
        let suite = "Signage.Test.Save.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let projects = test.appendingPathComponent("Projects")
        func allowWriting(_ allowed: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: projects.path)
        }
        defer {
            try? allowWriting(true)
            try? FileManager.default.removeItem(at: test)
            defaults.removePersistentDomain(forName: suite)
        }
        let workspace = Workspace(storage: Storage(root: test), defaults: defaults, keychain: Keychain(service: suite))
        workspace.saveRetryDelay = .milliseconds(200)
        await workspace.load()
        try allowWriting(false)
        workspace.edit { $0.name = "Saved later" }
        try await eventually("save failure") { workspace.alert != nil }
        #expect(await workspace.prepareForTermination() == false)
        workspace.alert = nil
        try await Task.sleep(for: .milliseconds(600))
        #expect(workspace.alert == nil)
        try allowWriting(true)
        let file = projects.appendingPathComponent("\(try #require(workspace.local).id.uuidString).json")
        try await eventually("save again") {
            (try? JSONDecoder().decode(Document.self, from: Data(contentsOf: file)))?.draft.name == "Saved later"
        }
        #expect(await workspace.prepareForTermination())
    }

    @Test(arguments: ["zip", ProjectArchive.projectExtension])
    func testSingleFileProjectArchiveNameWithBracketsNeverOpensItsNeighbour(pathExtension: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SignageNames-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try await storage.open()
        for name in ["案内1.\(pathExtension)", "案内[1].\(pathExtension)"] {
            try await storage.export(Document(project: Project(name: name)), to: root.appendingPathComponent(name))
        }
        let bracketed = "案内[1].\(pathExtension)"
        #expect(try await storage.importProject(root.appendingPathComponent(bracketed)).draft.name == bracketed)
    }

    @MainActor
    @Test
    func testOnlyAddressesOnAttachedNetworksAreOnLink() {
        func onLink(_ address: String) -> Bool { Networking.isOnLink(.hostPort(host: NWEndpoint.Host(address), port: 1)) }
        #expect(!onLink("8.8.8.8"))
        #expect(!onLink("2001:4860:4860::8888"))
        for address in Host.current().addresses where address.hasPrefix("192.168.") { #expect(onLink(address)) }
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SIGNAGE_LOOPBACK_TEST"] == "1"))
    func testUnreadableRegistrationsAreNotOverwritten() throws {
        let keychain = Keychain(service: "Signage.Test.Unread.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: keychain.service))
        defer {
            try? keychain.delete("clients")
            defaults.removePersistentDomain(forName: keychain.service)
        }
        let unreadable = Data("unreadable".utf8)
        try keychain.write(unreadable, to: "clients")
        let network = Networking(storage: Storage(root: FileManager.default.temporaryDirectory), defaults: defaults, keychain: keychain)
        #expect(throws: (any Error).self) { try network.revoke(UUID()) }
        #expect(try keychain.read("clients") == unreadable)
        let client = ClientCredential(id: UUID(), name: "Test", token: "token")
        try keychain.write(JSONEncoder().encode([client]), to: "clients")
        try network.revoke(UUID())
        #expect(network.clients.map(\.id) == [client.id])
    }

    @MainActor
    @Test
    func testNativeVideoSkipsMissingLoopsAndReleasesInBento() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignageVideo-\(UUID())")
        defer { try? FileManager.default.removeItem(at: test) }
        let storage = Storage(root: test)
        _ = try await storage.open()
        let source = test.appendingPathComponent("fixture.mov")
        try await makeMovie(at: source)
        let asset = try await storage.importMedia(source, kind: .video)
        let missing = Asset(id: String(repeating: "f", count: 64), name: "Missing.mov",
                            kind: .video, ext: "mov", bytes: 42)
        let first = Clip(asset: asset)
        let second = Clip(asset: asset)
        var project = Project(playlist: Playlist(items: [Clip(asset: missing), first, second]))
        let playback = Playback(storage: storage)
        playback.setProject(project)
        playback.setOutput("test", isActive: true)
        #expect(playback.player == nil)

        project.layout.mode = .videoTop
        playback.setProject(project)
        #expect(playback.status.clip == first.id)
        playback.command(.pause)
        #expect(!playback.status.playing)
        playback.command(.nextVideo)
        #expect(playback.status.clip == second.id)
        playback.command(.play)
        try await eventually("AVFoundation loop") { playback.status.clip == first.id }

        project.layout.mode = .bento
        playback.setProject(project)
        #expect(playback.player == nil)
        #expect(playback.status.clip == nil)
        playback.setOutput("stopped", isActive: false)
    }

    private func makeMovie(at url: URL, side: Int = 64, luma: ((Int, Int) -> UInt8)? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: side, kCVPixelBufferHeightKey as String: side
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SignageError("Could not create the video fixture.") }
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(pixels.pixelBufferPool)
        for frame in 0..<12 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? SignageError("Video fixture writer stopped.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let address = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(address, Int32(32 + frame * 5), CVPixelBufferGetDataSize(pixelBuffer))
                if let luma {
                    for y in 0..<side {
                        for x in 0..<side { memset(address + y * CVPixelBufferGetBytesPerRow(pixelBuffer) + x * 4, Int32(luma(x, y)), 4) }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            guard pixels.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 24)) else {
                throw writer.error ?? SignageError("Could not write the fixture frame.")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SIGNAGE_LOOPBACK_TEST"] == "1"))
    func testPinnedTLSLoopbackAndReconnection() async throws {
        let test = FileManager.default.temporaryDirectory.appendingPathComponent("SignageLAN-\(UUID())")
        let hostKeychain = Keychain(service: "Signage.Test.Host.\(UUID())")
        let clientKeychain = Keychain(service: "Signage.Test.Client.\(UUID())")
        let hostDefaults = try #require(UserDefaults(suiteName: hostKeychain.service))
        let clientDefaults = try #require(UserDefaults(suiteName: clientKeychain.service))
        let host = Workspace(storage: Storage(root: test.appendingPathComponent("Host")), defaults: hostDefaults, keychain: hostKeychain)
        let controller = Workspace(storage: Storage(root: test.appendingPathComponent("Controller")), defaults: clientDefaults, keychain: clientKeychain)
        defer {
            controller.network.disconnect()
            controller.network.stopBrowsing()
            host.network.stopServer()
            cleanIdentity(hostKeychain, host: host.network.id)
            try? clientKeychain.delete("hosts")
            hostDefaults.removePersistentDomain(forName: hostKeychain.service)
            clientDefaults.removePersistentDomain(forName: clientKeychain.service)
            try? FileManager.default.removeItem(at: test)
        }
        await host.load()
        await controller.load()
        host.network.startServer(port: 0)
        try await eventually("listener", details: { host.network.serverMessage }) { host.network.listening }
        let port = try #require(host.network.boundPort)
        let pin = try #require(host.network.fingerprint)
        host.network.issueCode()
        let code = try #require(host.network.pairing?.value)

        let wrongPin = String(repeating: "0", count: 64)
        try controller.network.connectNew(discovered: nil, address: "127.0.0.1", port: port, pin: wrongPin, code: code)
        try await eventually("reject incorrect pin") { !controller.network.connecting }
        #expect(!(controller.network.connected))
        #expect(host.network.pairing?.remaining == 5)

        let rogue = WireLink(NWConnection(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                         using: TLSIdentity.parameters(fingerprint: pin)))
        var gotRejection = false
        rogue.onReady = { Task { try? await rogue.send(.request(UUID(), .playback(.stopOutput))) } }
        rogue.onMessage = { message in if case .reject = message { gotRejection = true } }
        rogue.start()
        try await eventually("reject unauthenticated operation") { gotRejection }
        rogue.close()

        let wrongCode = code == "000000" ? "000001" : "000000"
        try controller.network.connectNew(discovered: nil, address: "127.0.0.1", port: port, pin: pin, code: wrongCode)
        try await eventually("reject incorrect code") { !controller.network.connecting }
        #expect(!(controller.network.connected))
        #expect(host.network.pairing?.remaining == 4)
        try controller.network.connectNew(discovered: nil, address: "127.0.0.1", port: port, pin: pin, code: code)
        try await eventually("pair + initial snapshot", details: { controller.network.controllerMessage }) {
            controller.network.connected && controller.remote != nil
        }
        #expect(host.network.pairing == nil)
        #expect(host.network.clientCount == 1)
        #expect(controller.remote?.document == host.local)

        let source = test.appendingPathComponent("overlay.png")
        try makePNG(at: source)
        let asset = try await controller.storage.importMedia(source, kind: .image)
        try await controller.network.uploadAsset(asset)
        #expect(host.storage.contains(asset))
        controller.edit {
            $0.pages[0].layers.append(.image(Rect(x: 10, y: 10, width: 80, height: 80), asset: asset))
        }
        try await eventually("remote edit") { host.local?.draft.assets.contains(asset) == true && !controller.editPending }
        controller.undo()
        try await eventually("remote undo") { host.local?.draft.assets.contains(asset) == false && !controller.editPending }
        controller.redo()
        try await eventually("remote redo") { host.local?.draft.assets.contains(asset) == true && !controller.editPending }
        controller.publish()
        try await eventually("remote publish") { host.local?.published.assets.contains(asset) == true && !controller.editPending }

        // Cancel uploads at different moments. Late data must not cost the connection.
        let large = test.appendingPathComponent("large.png")
        try makePNG(at: large, size: 2400) { context in
            guard let data = context.data else { return }
            arc4random_buf(data, context.bytesPerRow * context.height)
        }
        let noise = try await controller.storage.importMedia(large, kind: .image)
        for delay in [0, 5, 20, 40, 60, 90] {
            let transfer = Task { try await controller.network.uploadAsset(noise) }
            try await Task.sleep(for: .milliseconds(delay))
            transfer.cancel()
            _ = try? await transfer.value
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.network.connected)
        try await controller.network.uploadAsset(noise)
        #expect(host.storage.contains(noise))

        // Edits made while the host still answers another operation are kept, and so are commands during an edit.
        #expect(controller.alert == nil)
        controller.mode(controller.document?.mode == .live ? .preview : .live, decision: .apply)
        #expect(controller.editPending)
        controller.edit { $0.name = "During a mode change" }
        try await eventually("edit during a mode change", details: { controller.alert }) {
            !controller.editPending && host.local?.draft.name == "During a mode change"
        }
        controller.selectDisplay(nil)
        controller.edit { $0.name = "After a command" }
        try await eventually("edit after a command", details: { controller.alert }) {
            !controller.editPending && host.local?.draft.name == "After a command"
        }
        controller.edit { $0.name = "Before a failing command" }
        controller.command(.startOutput)
        try await eventually("command during an edit") { controller.alert != nil }
        #expect(host.local?.draft.name == "Before a failing command")
        controller.alert = nil
        for step in 1...120 {
            controller.edit { $0.name = "Drag \(step)" }
            try await Task.sleep(for: .milliseconds(8))
        }
        try await eventually("fast edits", details: { controller.alert }) {
            !controller.editPending && host.local?.draft.name == "Drag 120"
        }
        #expect(controller.alert == nil)

        controller.network.disconnect()
        try await eventually("explicit disconnect") { host.network.clientCount == 0 }
        let saved = try #require(controller.network.trusted.first)
        controller.network.connectSaved(saved)
        try await eventually("saved one-click reconnect") { controller.remote?.document == host.local }
        host.network.stopServer()
        try await eventually("detect socket loss") { !controller.network.connected }
        host.edit { $0.name = "Changed while disconnected" }
        host.network.startServer(port: port)
        try await eventually("automatic reconnect") {
            controller.network.connected && controller.remote?.document?.draft.name == "Changed while disconnected"
        }
        try host.network.revoke(controller.network.id)
        try await eventually("revoke credentials") { !controller.network.connected && !controller.network.connecting }
        #expect(host.network.clients.isEmpty)
        await host.flush()
    }

    @MainActor
    private func eventually(_ description: String, details: () -> String? = { nil }, condition: () -> Bool) async throws {
        for _ in 0..<180 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SignageError("\(description): \(details() ?? "timed out")")
    }

    private func cleanIdentity(_ keychain: Keychain, host: UUID) {
        try? keychain.delete("certificate.\(host.uuidString)")
        try? keychain.delete("clients")
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data((keychain.service + ".tls." + host.uuidString).utf8)
        ] as CFDictionary)
        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: "Signage \(host.uuidString)"
        ] as CFDictionary)
    }

    private func makePNG(at url: URL, size: Int = 16, draw: ((CGContext) -> Void)? = nil) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                             bytesPerRow: size * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if let draw {
            draw(context)
        } else {
            context.setFillColor(CGColor(red: 0, green: 1, blue: 0.5, alpha: 0.5))
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}
