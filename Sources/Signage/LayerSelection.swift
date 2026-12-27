import AppKit
import SwiftUI

/// Layers on the pasteboard. Children remember their card so that they can return to it.
struct LayerClip: Codable, Equatable {
    struct Item: Codable, Equatable {
        var layer: Layer
        var card: UUID?
    }

    static let type = NSPasteboard.PasteboardType("jp.signage.layers")
    var items: [Item]

    static func read(from pasteboard: NSPasteboard = .general) -> LayerClip? {
        guard let data = pasteboard.data(forType: type), data.count <= Document.maxEncodedBytes,
              let clip = try? JSONDecoder().decode(LayerClip.self, from: data), !clip.items.isEmpty,
              clip.items.allSatisfy({ $0.layer.isValid(child: $0.card != nil) }) else { return nil }
        return clip
    }

    func write(to pasteboard: NSPasteboard = .general) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        pasteboard.clearContents()
        pasteboard.setData(data, forType: Self.type)
    }
}

enum LayerOrder { case forward, backward, front, back }

extension Page {
    private static let pasteOffset = 16.0

    /// Back-to-front IDs of every layer, children directly after their card.
    var allLayerIDs: [UUID] { layers.flatMap { [$0.id] + $0.children.map(\.id) } }

    func isLocked(_ id: UUID) -> Bool { layer(id)?.locked == true || parent(of: id)?.locked == true }

    /// The selected layers in stacking order, leaving out children that already travel with a selected card.
    func topmost(_ ids: Set<UUID>) -> [Layer] {
        layers.flatMap { ids.contains($0.id) ? [$0] : $0.children.filter { ids.contains($0.id) } }
    }

    func editable(_ ids: Set<UUID>) -> [Layer] { topmost(ids).filter { !isLocked($0.id) } }

    func clip(_ ids: Set<UUID>) -> LayerClip {
        LayerClip(items: topmost(ids).map { .init(layer: $0, card: parent(of: $0.id)?.id) })
    }

    mutating func remove(_ ids: Set<UUID>) {
        let removed = Set(editable(ids).map(\.id))
        layers.removeAll { removed.contains($0.id) }
        for index in layers.indices { layers[index].children.removeAll { removed.contains($0.id) } }
    }

    mutating func duplicate(_ ids: Set<UUID>) -> Set<UUID> {
        var added = Set<UUID>()
        for item in editable(ids) {
            var copy = item.duplicated()
            copy.frame.x += Self.pasteOffset
            copy.frame.y += Self.pasteOffset
            copy.name += " のコピー"
            updateSiblings(of: item.id) { list in
                guard let index = list.firstIndex(where: { $0.id == item.id }) else { return }
                list.insert(copy, at: index + 1)
            }
            added.insert(copy.id)
        }
        return added
    }

    /// Cards go on the canvas. Other layers go into `card`, or else back where they were copied from.
    /// Returns nil without changing the page when text or video has no card to go into.
    mutating func paste(_ clip: LayerClip, into card: UUID?) -> Set<UUID>? {
        func available(_ id: UUID?) -> UUID? {
            id.flatMap { id in layers.first { $0.id == id && $0.kind == .card && !$0.locked }?.id }
        }
        var copies: [(Layer, UUID?)] = []
        for item in clip.items {
            let target = item.layer.kind == .card ? nil : available(card) ?? available(item.card)
            if target == nil, item.layer.kind == .text || item.layer.kind == .video { return nil }
            var copy = item.layer.duplicated()
            copy.locked = false
            if let target, target != item.card, let bounds = layer(target)?.frame,
               !copy.frame.cg.intersects(CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)) {
                copy.frame.x = 24
                copy.frame.y = 24
            }
            copies.append((copy, target))
        }
        // Shift the whole group until no copy hides an identical layer.
        func siblings(_ target: UUID?) -> [Layer] { target.flatMap { layer($0)?.children } ?? layers }
        var offset = 0.0
        while offset < 1024, copies.contains(where: { copy, target in
            siblings(target).contains {
                $0.kind == copy.kind && $0.frame.x == copy.frame.x + offset && $0.frame.y == copy.frame.y + offset
            }
        }) { offset += Self.pasteOffset }
        for (item, target) in copies {
            var copy = item
            copy.frame.x += offset
            copy.frame.y += offset
            if let target { updateLayer(target) { $0.children.append(copy) } }
            else { layers.append(copy) }
        }
        return Set(copies.map(\.0.id))
    }

    /// Moves layers within their own siblings and keeps the selected layers in their relative order.
    mutating func reorder(_ ids: Set<UUID>, _ order: LayerOrder) {
        let moving = Set(editable(ids).map(\.id))
        func arrange(_ list: inout [Layer]) {
            guard list.contains(where: { moving.contains($0.id) }) else { return }
            switch order {
            case .front: list = list.filter { !moving.contains($0.id) } + list.filter { moving.contains($0.id) }
            case .back: list = list.filter { moving.contains($0.id) } + list.filter { !moving.contains($0.id) }
            case .forward:
                for index in list.indices.dropLast().reversed()
                where moving.contains(list[index].id) && !moving.contains(list[index + 1].id) {
                    list.swapAt(index, index + 1)
                }
            case .backward:
                for index in list.indices.dropFirst()
                where moving.contains(list[index].id) && !moving.contains(list[index - 1].id) {
                    list.swapAt(index, index - 1)
                }
            }
        }
        arrange(&layers)
        for index in layers.indices { arrange(&layers[index].children) }
    }

    /// Aligns layers with one another using their positions on the canvas.
    mutating func align(_ ids: Set<UUID>, layout: Layout, _ edge: LayerEdge) {
        let frames = editable(ids).compactMap { item in canvasFrame(of: item.id, layout: layout).map { (item.id, $0.cg) } }
        guard let first = frames.first?.1 else { return }
        let bounds = frames.dropFirst().reduce(first) { $0.union($1.1) }
        for (id, frame) in frames {
            updateLayer(id) {
                switch edge {
                case .left: $0.frame.x += bounds.minX - frame.minX
                case .centerX: $0.frame.x += bounds.midX - frame.midX
                case .right: $0.frame.x += bounds.maxX - frame.maxX
                case .top: $0.frame.y += bounds.minY - frame.minY
                case .centerY: $0.frame.y += bounds.midY - frame.midY
                case .bottom: $0.frame.y += bounds.maxY - frame.maxY
                }
            }
        }
    }
}

enum LayerEdge: CaseIterable, Identifiable {
    case left, centerX, right, top, centerY, bottom

    var id: Self { self }
    var title: String {
        switch self {
        case .left: "左端"
        case .centerX: "左右中央"
        case .right: "右端"
        case .top: "上端"
        case .centerY: "上下中央"
        case .bottom: "下端"
        }
    }
    var symbol: String {
        switch self {
        case .left: "align.horizontal.left"
        case .centerX: "align.horizontal.center"
        case .right: "align.horizontal.right"
        case .top: "align.vertical.top"
        case .centerY: "align.vertical.center"
        case .bottom: "align.vertical.bottom"
        }
    }
}

/// Receives the standard Edit menu actions and canvas keys while the layer editor is active.
/// As an ordinary responder it leaves copy and paste in text fields alone.
struct LayerCommands: NSViewRepresentable {
    var focus: LayerFocus
    var hasSelection: Bool
    var copy: () -> Void
    var paste: () -> Void
    var delete: () -> Void
    var duplicate: () -> Void
    var selectAll: () -> Void
    var deselect: () -> Void
    var nudge: (Double, Double) -> Void

    func makeNSView(context: Context) -> LayerCommandView {
        let view = LayerCommandView()
        view.commands = self
        focus.view = view
        return view
    }

    func updateNSView(_ view: LayerCommandView, context: Context) {
        view.commands = self
        focus.view = view
    }
}

@MainActor
final class LayerFocus {
    fileprivate(set) weak var view: LayerCommandView?

    func take() {
        guard let view, let window = view.window, window.firstResponder !== view else { return }
        window.makeFirstResponder(view)
        // Typing has ended, so ⌘Z now belongs to the project's own history.
        window.undoManager?.removeAllActions()
    }
}

@MainActor
final class LayerCommandView: NSView, NSMenuItemValidation {
    fileprivate var commands: LayerCommands?

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc func copy(_ sender: Any?) { commands?.copy() }
    @objc func cut(_ sender: Any?) { commands?.copy(); commands?.delete() }
    @objc func paste(_ sender: Any?) { commands?.paste() }
    @objc func delete(_ sender: Any?) { commands?.delete() }
    @objc func duplicateLayers(_ sender: Any?) { commands?.duplicate() }
    override func selectAll(_ sender: Any?) { commands?.selectAll() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)): NSPasteboard.general.availableType(from: [LayerClip.type]) != nil
        case #selector(selectAll(_:)): true
        default: commands?.hasSelection == true
        }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control]), let key = event.specialKey else {
            if event.keyCode == 53 { commands?.deselect() } else { super.keyDown(with: event) }
            return
        }
        let step: Double = event.modifierFlags.contains(.shift) ? 10 : 1
        switch key {
        case .leftArrow: commands?.nudge(-step, 0)
        case .rightArrow: commands?.nudge(step, 0)
        case .upArrow: commands?.nudge(0, -step)
        case .downArrow: commands?.nudge(0, step)
        case .delete, .deleteForward, .backspace: commands?.delete()
        default: super.keyDown(with: event)
        }
    }
}
