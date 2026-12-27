import AppKit
import SwiftUI

/// The part of the canvas that the editor shows. Points are in the editor's view, measured from its top left.
struct CanvasViewport: Equatable {
    static let maximumScale = 4.0
    /// Space kept around the canvas so that its edges can be reached when enlarged.
    private static let margin = 40.0

    var size = CGSize.zero
    /// Nil fits the whole canvas, also while the window is being resized.
    private var enlarged: Double?
    /// The canvas point in the middle of the view.
    private var center = CGPoint(x: Layout.canvas.width / 2, y: Layout.canvas.height / 2)

    var isFitted: Bool { enlarged == nil || scale <= fittedScale }

    var fittedScale: Double {
        max(0.04, min((size.width - 38) / Layout.canvas.width, (size.height - 40) / Layout.canvas.height))
    }

    var scale: Double { max(fittedScale, enlarged ?? 0) }

    /// The top-left corner of the canvas.
    var origin: CGPoint {
        CGPoint(x: size.width / 2 - clamped(center.x, length: Layout.canvas.width, view: size.width) * scale,
                y: size.height / 2 - clamped(center.y, length: Layout.canvas.height, view: size.height) * scale)
    }

    func canvasPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
    }

    func viewPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + origin.x, y: point.y * scale + origin.y)
    }

    mutating func fit() { enlarged = nil }

    /// Changes the scale while the canvas point under `anchor` stays where it is.
    mutating func zoom(to value: Double, at anchor: CGPoint? = nil) {
        let anchor = anchor ?? CGPoint(x: size.width / 2, y: size.height / 2)
        let fixed = canvasPoint(anchor)
        guard value > fittedScale else { fit(); return }
        let scale = min(value, max(Self.maximumScale, fittedScale))
        enlarged = scale
        setCenter(CGPoint(x: fixed.x + (size.width / 2 - anchor.x) / scale,
                          y: fixed.y + (size.height / 2 - anchor.y) / scale))
    }

    mutating func pan(x: Double, y: Double) {
        guard !isFitted else { return }
        // Start from the clamped position, so a view resting on an edge responds at once.
        let middle = canvasPoint(CGPoint(x: size.width / 2, y: size.height / 2))
        setCenter(CGPoint(x: middle.x - x / scale, y: middle.y - y / scale))
    }

    /// Enlarges `rect` until it fills most of the view.
    mutating func show(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        let scale = min(size.width / rect.width, size.height / rect.height) * 0.7
        zoom(to: scale)
        setCenter(CGPoint(x: rect.midX, y: rect.midY))
    }

    /// Scrolls to `rect` only when none of it is visible.
    mutating func reveal(_ rect: CGRect) {
        guard !isFitted else { return }
        let visible = CGRect(origin: canvasPoint(.zero), size: CGSize(width: size.width / scale, height: size.height / scale))
        if !visible.intersects(rect) { setCenter(CGPoint(x: rect.midX, y: rect.midY)) }
    }

    private mutating func setCenter(_ point: CGPoint) {
        center = CGPoint(x: clamped(point.x, length: Layout.canvas.width, view: size.width),
                         y: clamped(point.y, length: Layout.canvas.height, view: size.height))
    }

    private func clamped(_ value: Double, length: Double, view: Double) -> Double {
        let reach = (view / 2 - Self.margin) / scale
        guard reach * 2 < length else { return length / 2 }
        return min(length - reach, max(reach, value))
    }
}

/// Holds the viewport outside the editor's own state, so panning redraws only the canvas.
@MainActor
final class CanvasZoom: ObservableObject {
    static let step = 1.25
    @Published var viewport = CanvasViewport()
    var selection: CGRect?

    /// Buttons and shortcuts enlarge around the selected layer when it is visible.
    func zoom(by factor: Double) {
        let anchor = selection.map { viewport.viewPoint(CGPoint(x: $0.midX, y: $0.midY)) }
        let visible = anchor.map { CGRect(origin: .zero, size: viewport.size).contains($0) } == true
        viewport.zoom(to: viewport.scale * factor, at: visible ? anchor : nil)
    }

    func showSelection() {
        if let selection { viewport.show(selection) } else { NSSound.beep() }
    }
}

struct CanvasZoomControls: View {
    @ObservedObject var zoom: CanvasZoom
    var hasSelection: Bool

    var body: some View {
        HStack(spacing: 5) {
            Button("縮小", systemImage: "minus.magnifyingglass") { zoom.zoom(by: 1 / CanvasZoom.step) }
                .help("縮小（⌘−）").disabled(zoom.viewport.isFitted)
            Menu("\(Int((zoom.viewport.scale * 100).rounded()))%") {
                Button("画面に合わせる") { zoom.viewport.fit() }
                Button("選択したレイヤーを拡大") { zoom.showSelection() }.disabled(!hasSelection)
                Divider()
                ForEach([50, 100, 200, 400], id: \.self) { percent in
                    Button("\(percent)%") { zoom.zoom(by: Double(percent) / 100 / zoom.viewport.scale) }
                        .disabled(Double(percent) / 100 < zoom.viewport.fittedScale)
                }
            }
            .font(.caption.monospacedDigit())
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .frame(minWidth: 34)
            .help("表示倍率。ピンチ、または ⌘ を押しながらのスクロールでも変更できます")
            Button("拡大", systemImage: "plus.magnifyingglass") { zoom.zoom(by: CanvasZoom.step) }
                .help("拡大（⌘+）").disabled(zoom.viewport.scale >= CanvasViewport.maximumScale)
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}

private struct CanvasZoomKey: FocusedValueKey { typealias Value = CanvasZoom }

extension FocusedValues {
    /// Present only while the Bento canvas can be edited.
    var canvasZoom: CanvasZoom? {
        get { self[CanvasZoomKey.self] }
        set { self[CanvasZoomKey.self] = newValue }
    }
}

struct CanvasZoomCommands: Commands {
    @FocusedValue(\.canvasZoom) private var zoom

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Group {
                Button("キャンバスを拡大") { zoom?.zoom(by: CanvasZoom.step) }.keyboardShortcut("+")
                Button("キャンバスを縮小") { zoom?.zoom(by: 1 / CanvasZoom.step) }.keyboardShortcut("-")
                Button("キャンバスを画面に合わせる") { zoom?.viewport.fit() }.keyboardShortcut("0")
                Button("選択したレイヤーを拡大") { zoom?.showSelection() }.keyboardShortcut("9")
            }
            .disabled(zoom == nil)
        }
    }
}

/// Turns scrolling and pinching over the canvas into viewport changes.
struct CanvasScrolling: NSViewRepresentable {
    var zoom: CanvasZoom
    /// False during a drag, which measures its movement on the canvas and must not have it move underneath.
    var enabled: Bool

    func makeNSView(context: Context) -> ScrollView { ScrollView() }

    func updateNSView(_ view: ScrollView, context: Context) {
        view.zoom = zoom
        view.enabled = enabled
    }

    static func dismantleNSView(_ view: ScrollView, coordinator: ()) { view.stop() }

    /// SwiftUI has no scroll-wheel gesture and claims these events, so they are read before dispatch.
    final class ScrollView: NSView {
        weak var zoom: CanvasZoom?
        var enabled = true
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// Returns whether the event was used.
        func handle(_ event: NSEvent) -> Bool {
            guard let zoom, let window, event.window === window, window.attachedSheet == nil else { return false }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return false }
            guard enabled else { return true }
            if event.type == .magnify {
                zoom.viewport.zoom(to: zoom.viewport.scale * max(0.1, 1 + event.magnification), at: point)
                return true
            }
            // A mouse wheel reports lines rather than points.
            let unit = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            if event.modifierFlags.contains(.command) {
                let delta = min(60, max(-60, event.scrollingDeltaY * unit))
                zoom.viewport.zoom(to: zoom.viewport.scale * exp(delta * 0.01), at: point)
                return true
            }
            guard !zoom.viewport.isFitted else { return false }
            zoom.viewport.pan(x: event.scrollingDeltaX * unit, y: event.scrollingDeltaY * unit)
            return true
        }
    }
}
