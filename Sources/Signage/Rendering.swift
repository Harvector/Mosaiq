import AppKit
import AVFoundation
import ImageIO
import QuartzCore
import SwiftUI

extension Ink {
    var ns: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    var cg: CGColor { ns.cgColor }
    var swiftUI: Color { Color(nsColor: ns) }

    init(_ color: Color) {
        let rgb = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: rgb.alphaComponent)
    }
}

extension TextStyle {
    var registeredFont: NSFont? {
        guard !font.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let base = NSFont(name: font, size: size) ?? NSFontManager.shared.font(withFamily: font, traits: [], weight: 5, size: size) else { return nil }
        let descriptor = base.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: fontWeight.rawValue]
        ])
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    var fontIsMissing: Bool { !font.trimmingCharacters(in: .whitespaces).isEmpty && registeredFont == nil }

    private var fontWeight: NSFont.Weight {
        switch weight {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
    }

    func attributedText(_ value: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        switch alignment {
        case .left: paragraph.alignment = .left
        case .center: paragraph.alignment = .center
        case .right: paragraph.alignment = .right
        }
        return NSAttributedString(string: value, attributes: [
            .font: registeredFont ?? NSFont.systemFont(ofSize: size, weight: fontWeight),
            .foregroundColor: color.ns,
            .kern: tracking,
            .paragraphStyle: paragraph
        ])
    }
}

actor ImageCache {
    static let shared = ImageCache()
    private nonisolated let memory = Memory()

    /// The pixels an image layer covers. A plain layer skips pixels when it shrinks its contents, so
    /// images are resampled to this size first.
    struct Target: Equatable, Sendable {
        var width: Int
        var height: Int
        var keepsAspect: Bool

        init(size: CGSize, scale: Double, keepsAspect: Bool) {
            width = max(1, Int((size.width * scale).rounded()))
            height = max(1, Int((size.height * scale).rounded()))
            self.keepsAspect = keepsAspect
        }

        func key(_ url: URL) -> NSString { "\(width)x\(height) \(keepsAspect) \(url.absoluteString)" as NSString }
    }

    // NSCache supports concurrent lookups while the actor serializes decoding.
    private final class Memory: @unchecked Sendable {
        let cache = NSCache<NSURL, CGImage>()
        let resampled = NSCache<NSString, CGImage>()

        init() {
            resampled.totalCostLimit = 48 * 1024 * 1024
            resampled.countLimit = 48
            cache.totalCostLimit = 96 * 1024 * 1024
            cache.countLimit = 48
        }
    }

    nonisolated func cached(_ url: URL) -> CGImage? { memory.cache.object(forKey: url as NSURL) }

    nonisolated func cached(_ url: URL, for target: Target) -> CGImage? {
        memory.resampled.object(forKey: target.key(url))
    }

    func image(at url: URL, for target: Target) -> CGImage? {
        if let image = cached(url, for: target) { return image }
        guard let image = image(at: url), !Task.isCancelled else { return nil }
        let result = Self.resample(image, to: target)
        if result !== image {
            memory.resampled.setObject(result, forKey: target.key(url), cost: result.bytesPerRow * result.height)
        }
        return result
    }

    /// Returns `image` itself when it would not shrink.
    static func resample(_ image: CGImage, to target: Target) -> CGImage {
        var x = Double(target.width) / Double(image.width)
        var y = Double(target.height) / Double(image.height)
        if target.keepsAspect { x = min(x, y); y = x }
        guard min(x, y) < 1 else { return image }
        let width = max(1, Int((Double(image.width) * min(1, x)).rounded()))
        let height = max(1, Int((Double(image.height) * min(1, y)).rounded()))
        let native = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        for space in [native, CGColorSpace(name: CGColorSpace.sRGB)].compactMap({ $0 }) {
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { continue }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            if let result = context.makeImage() { return result }
        }
        return image
    }

    func image(at url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = url as NSURL
        if let image = cached(url) { return image }
        guard let source = CGImageSourceCreateWithURL(key, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560
              ] as CFDictionary) else { return nil }
        memory.cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

/// Decides which alternative text is due. Every text layer on a page counts from the same start time,
/// so equal intervals always change together and late wake-ups never accumulate.
enum TextRotation {
    static func step(elapsed: TimeInterval, interval: TimeInterval) -> Int {
        max(0, Int((elapsed / interval + 1e-6).rounded(.down)))
    }

    static func nextChange(elapsed: TimeInterval, intervals: [TimeInterval]) -> TimeInterval? {
        intervals.map { Double(step(elapsed: elapsed, interval: $0) + 1) * $0 }.min()
    }
}

@MainActor
final class SignageSurface: NSView {
    private let canvas = CALayer()
    private let artwork = CALayer()
    private let footer = CATextLayer()
    private let playerLayer = AVPlayerLayer()
    private var renderedPage: Page?
    private var renderedLayout: Layout?
    private var lastAssetEpoch = -1
    private var animated = false
    private var footerText: String?
    private struct RotatingText {
        var label: CATextLayer
        var style: TextStyle
        var step: Int
    }

    private var rotatingTexts: [RotatingText] = []
    private var rotation: Task<Void, Never>?
    private var pageStart = ContinuousClock.now
    private struct PlacedImage {
        var layer: CALayer
        var url: URL
        var keepsAspect: Bool
    }

    private var images: [UUID: PlacedImage] = [:]
    private var imageTasks: [Task<Void, Never>] = []
    private var imageRefresh: Task<Void, Never>?
    private var pixelScale = 1.0
    private var textLayers: [CATextLayer] = []
    private var textScale: CGFloat = 1
    private var positions: [UUID: PositionedLayer] = [:]
    private var placements: [UUID: Rect] = [:]
    private var cardVideos: [UUID: CardLoopVideo] = [:]
    private var usedCardVideos = Set<UUID>()

    /// What the neighbouring pages show, ready before they appear. The shared cache may drop images at any
    /// time, so they are held here.
    private struct Ahead {
        var pages: [Page] = []
        var storage: Storage?
        var images: [NSString: CGImage] = [:]
        var requested = Set<NSString>()
        var tasks: [NSString: Task<Void, Never>] = [:]
        var videos: [UUID: CardLoopVideo] = [:]
    }

    private var ahead = Ahead()

    private struct PositionedLayer {
        var layer: CALayer
        var frame: Rect

        func move(to rect: Rect) {
            let bounds = rect.cg
            layer.bounds.size = bounds.size
            layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    // The flipped view gives its backing layer a top-left origin, which every sublayer inherits, so
    // model coordinates apply as they are. isGeometryFlipped toggles the inherited direction:
    // setting it on a sublayer would turn that subtree upside down.
    override var isFlipped: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Ink.black.cg
        layer?.masksToBounds = true
        layer?.isGeometryFlipped = true
        canvas.anchorPoint = .zero
        canvas.bounds = Layout.canvas.cg
        canvas.masksToBounds = true
        artwork.frame = Layout.canvas.cg
        artwork.masksToBounds = true
        footer.frame = CGRect(x: 0, y: 1874, width: 1080, height: 46)
        footer.alignmentMode = .center
        footer.backgroundColor = Ink(red: 0, green: 0, blue: 0, alpha: 0.78).cg
        footer.isHidden = true
        playerLayer.backgroundColor = Ink.black.cg
        playerLayer.videoGravity = .resizeAspect
        canvas.addSublayer(playerLayer)
        canvas.addSublayer(artwork)
        canvas.addSublayer(footer)
        layer?.addSublayer(canvas)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        rotation?.cancel()
        imageRefresh?.cancel()
        imageTasks.forEach { $0.cancel() }
        ahead.tasks.values.forEach { $0.cancel() }
    }

    override func layout() {
        super.layout()
        let scale = min(bounds.width / Layout.canvas.width, bounds.height / Layout.canvas.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.position = CGPoint(x: (bounds.width - Layout.canvas.width * scale) / 2,
                                  y: (bounds.height - Layout.canvas.height * scale) / 2)
        canvas.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        let newPixelScale = scale * (window?.backingScaleFactor ?? 2)
        if newPixelScale > 0, newPixelScale != pixelScale {
            pixelScale = newPixelScale
            refreshMedia()
        }
        let newTextScale = max(0.25, min(4, newPixelScale))
        if abs(newTextScale - textScale) > 0.03 {
            textScale = newTextScale
            footer.contentsScale = newTextScale
            textLayers.forEach { $0.contentsScale = newTextScale }
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() }
        needsLayout = true
    }

    func stop() {
        stopRotation()
        cancelImageTasks()
        images.removeAll()
        playerLayer.player = nil
        cardVideos.values.forEach { $0.stop() }
        cardVideos.removeAll()
        dropAhead()
        positions.removeAll()
        placements = [:]
        artwork.sublayers = []
        renderedLayout = nil
        renderedPage = nil
    }

    func update(layout: Layout, page: Page?, storage: Storage, assetEpoch: Int = 0, player: AVPlayer? = nil,
                status: String? = nil, animate: Bool = false, playing: Bool = true,
                placements: [UUID: Rect] = [:], upcoming: [Page] = []) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let video = layout.video {
            playerLayer.frame = video.cg
            playerLayer.isHidden = false
            if playerLayer.player !== player { playerLayer.player = player }
        } else {
            playerLayer.isHidden = true
            playerLayer.player = nil
        }
        if footerText != status {
            footerText = status
            footer.isHidden = status == nil
            let spacing = NSMutableParagraphStyle()
            spacing.alignment = .center
            spacing.paragraphSpacingBefore = 7
            footer.string = NSAttributedString(string: status ?? "", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .medium),
                .foregroundColor: NSColor.white,
                .paragraphStyle: spacing
            ])
        }
        defer {
            setPlacements(placements)
            cardVideos.values.forEach { $0.setPlaying(playing) }
            ahead.pages = upcoming
            ahead.storage = storage
            prepareAhead()
        }
        if lastAssetEpoch != assetEpoch { dropAhead() }
        guard renderedPage != page || renderedLayout != layout || lastAssetEpoch != assetEpoch || animated != animate else { return }
        if renderedPage?.id != page?.id {
            cardVideos.values.forEach { $0.stop() }
            cardVideos.removeAll()
            pageStart = .now
        }
        usedCardVideos.removeAll(keepingCapacity: true)
        positions.removeAll(keepingCapacity: true)
        self.placements = [:]
        defer {
            let removed = cardVideos.keys.filter { !usedCardVideos.contains($0) }
            for id in removed { cardVideos.removeValue(forKey: id)?.stop() }
        }
        if animate, let previous = renderedPage, let page, previous.id != page.id, renderedLayout == layout {
            applyTransition(page.timing, to: artwork)
        }
        animated = animate
        renderedLayout = layout
        renderedPage = page
        lastAssetEpoch = assetEpoch
        stopRotation()
        cancelImageTasks()
        let previousImages = images
        images.removeAll(keepingCapacity: true)
        textLayers.removeAll(keepingCapacity: true)
        artwork.sublayers = []
        canvas.backgroundColor = layout.background.cg
        guard let page else { return }

        let bento = layout.bento.cg
        if let fill = page.background {
            let background = CALayer()
            if layout.mode == .bento {
                background.frame = Layout.canvas.cg
            } else {
                let top = layout.mode == .videoTop ? Layout.videoHeight : 0
                background.frame = CGRect(x: 0, y: top, width: 1080, height: 1920 - Layout.videoHeight)
            }
            background.backgroundColor = fill.cg
            artwork.addSublayer(background)
        }

        for item in page.layers where !item.hidden {
            let visible = Self.showsVideo(item, bento: bento)
            let contents = render(item, storage: storage, animate: animate, videoVisible: visible)
            if item.kind == .card {
                let clipped = CALayer()
                clipped.frame = bento
                clipped.masksToBounds = true
                clipped.addSublayer(contents)
                artwork.addSublayer(clipped)
            } else {
                artwork.addSublayer(contents)
            }
        }
        for (id, image) in images {
            // Until the right size is ready, keep what this layer showed before.
            let previous = previousImages[id].flatMap { $0.url == image.url ? $0.layer.contents : nil }
            image.layer.contents = previous ?? ImageCache.shared.cached(image.url)
            load(image)
        }
        startRotation()
    }

    private func load(_ image: PlacedImage) {
        let target = ImageCache.Target(size: image.layer.bounds.size, scale: pixelScale, keepsAspect: image.keepsAspect)
        if let ready = ahead.images[target.key(image.url)] ?? ImageCache.shared.cached(image.url, for: target) {
            image.layer.contents = ready
            return
        }
        let url = image.url
        imageTasks.append(Task { [weak layer = image.layer] in
            guard !Task.isCancelled, let result = await ImageCache.shared.image(at: url, for: target),
                  !Task.isCancelled, let layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = result
            CATransaction.commit()
        })
    }

    private static func showsVideo(_ item: Layer, bento: CGRect) -> Bool {
        item.kind != .card || item.frame.cg.intersects(CGRect(origin: .zero, size: bento.size))
    }

    private static func showsVideo(_ child: Layer, in card: Layer) -> Bool {
        child.frame.cg.intersects(CGRect(x: 0, y: 0, width: card.frame.width, height: card.frame.height))
    }

    /// Loads the images of the neighbouring pages and the videos of the next one.
    private func prepareAhead() {
        guard let storage = ahead.storage, let layout = renderedLayout else { return }
        var keys = Set<NSString>(), videos = Set<UUID>()
        for (index, page) in ahead.pages.enumerated() {
            for item in page.layers where !item.hidden {
                prepareImage(item, storage: storage, keys: &keys)
                let visible = Self.showsVideo(item, bento: layout.bento.cg)
                for child in item.children where !child.hidden {
                    prepareImage(child, storage: storage, keys: &keys)
                    guard index == 0, animated, visible, Self.showsVideo(child, in: item), let style = child.video,
                          cardVideos[child.id] == nil,
                          storage.contains(style.asset), let url = storage.url(for: style.asset) else { continue }
                    videos.insert(child.id)
                    if ahead.videos[child.id]?.asset != style.asset {
                        ahead.videos[child.id]?.stop()
                        ahead.videos[child.id] = CardLoopVideo(asset: style.asset, url: url)
                    }
                    ahead.videos[child.id]?.configure(style, pixels: pixels(child.frame.cg.size))
                }
            }
        }
        for id in ahead.videos.keys.filter({ !videos.contains($0) }) { ahead.videos.removeValue(forKey: id)?.stop() }
        ahead.images = ahead.images.filter { keys.contains($0.key) }
        ahead.requested.formIntersection(keys)
        for key in ahead.tasks.keys.filter({ !keys.contains($0) }) { ahead.tasks.removeValue(forKey: key)?.cancel() }
    }

    private func prepareImage(_ item: Layer, storage: Storage, keys: inout Set<NSString>) {
        guard let style = item.image, let url = storage.url(for: style.asset) else { return }
        let target = ImageCache.Target(size: item.frame.cg.size, scale: pixelScale, keepsAspect: style.lockedAspect)
        let key = target.key(url)
        keys.insert(key)
        guard ahead.requested.insert(key).inserted else { return }
        // The page on screen comes first.
        ahead.tasks[key] = Task(priority: .utility) { [weak self] in
            let image = await ImageCache.shared.image(at: url, for: target)
            guard !Task.isCancelled, let self else { return }
            self.ahead.tasks[key] = nil
            self.ahead.images[key] = image
        }
    }

    /// Whether everything `page` shows can appear in the same frame as the page itself.
    func isReady(for page: Page) -> Bool {
        ahead.pages.contains(page) && ahead.tasks.isEmpty && ahead.videos.values.allSatisfy(\.layer.isReadyForDisplay)
    }

    private func dropAhead() {
        ahead.tasks.values.forEach { $0.cancel() }
        ahead.videos.values.forEach { $0.stop() }
        ahead = Ahead()
    }

    private func pixels(_ size: CGSize) -> CGSize {
        CGSize(width: size.width * pixelScale, height: size.height * pixelScale)
    }

    /// Matches images and videos to a new size. Zooming and resizing change it continuously, so this runs at intervals.
    private func refreshMedia() {
        guard !images.isEmpty || !cardVideos.isEmpty || !ahead.pages.isEmpty, imageRefresh == nil else { return }
        imageRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.cancelImageTasks()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.images.values.forEach(self.load)
            self.cardVideos.values.forEach { $0.fit(self.pixels($0.layer.bounds.size)) }
            CATransaction.commit()
            self.prepareAhead()
        }
    }

    private func cancelImageTasks() {
        imageRefresh?.cancel()
        imageRefresh = nil
        imageTasks.forEach { $0.cancel() }
        imageTasks.removeAll(keepingCapacity: true)
    }

    private func stopRotation() {
        rotation?.cancel()
        rotation = nil
        rotatingTexts.removeAll(keepingCapacity: true)
    }

    private var elapsed: TimeInterval {
        let duration = pageStart.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    /// One task drives every rotating text. It sleeps until an absolute deadline measured from `pageStart`.
    private func startRotation() {
        let intervals = rotatingTexts.map(\.style.timing.interval)
        guard !intervals.isEmpty else { return }
        let start = pageStart
        rotation = Task { [weak self] in
            while let next = self.flatMap({ TextRotation.nextChange(elapsed: $0.elapsed, intervals: intervals) }) {
                do { try await Task.sleep(until: start + .seconds(next), tolerance: .milliseconds(5), clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                self?.advanceTexts()
            }
        }
    }

    private func advanceTexts() {
        let elapsed = elapsed
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for index in rotatingTexts.indices {
            let item = rotatingTexts[index]
            let step = TextRotation.step(elapsed: elapsed, interval: item.style.timing.interval)
            guard step != item.step else { continue }
            rotatingTexts[index].step = step
            applyTransition(item.style.timing, to: item.label)
            item.label.string = item.style.attributedText(item.style.lines[step % item.style.lines.count])
        }
    }

    private func setPlacements(_ value: [UUID: Rect]) {
        guard value != placements else { return }
        let sizes = images.mapValues { $0.layer.bounds.size }
        defer { if images.contains(where: { $0.value.layer.bounds.size != sizes[$0.key] }) { refreshMedia() } }
        for id in placements.keys where value[id] == nil {
            if let positioned = positions[id] { positioned.move(to: positioned.frame) }
        }
        for (id, frame) in value { positions[id]?.move(to: frame) }
        placements = value
    }

    private func render(_ item: Layer, storage: Storage, animate: Bool, videoVisible: Bool) -> CALayer {
        let outer = CALayer()
        let position = PositionedLayer(layer: outer, frame: item.frame)
        position.move(to: item.frame)
        positions[item.id] = position
        outer.opacity = Float(item.opacity)
        if let style = item.card {
            let interior = CALayer()
            interior.frame = outer.bounds
            interior.cornerRadius = style.corner
            interior.masksToBounds = true
            interior.backgroundColor = style.fill.cg
            interior.borderColor = style.border.cg
            interior.borderWidth = style.borderWidth
            if style.gradient {
                let gradient = CAGradientLayer()
                gradient.frame = interior.bounds
                gradient.colors = [style.fill.cg, style.gradientEnd.cg]
                gradient.startPoint = CGPoint(x: 0, y: 0)
                gradient.endPoint = CGPoint(x: 1, y: 1)
                interior.addSublayer(gradient)
            }
            for child in item.children where !child.hidden {
                let visible = videoVisible && Self.showsVideo(child, in: item)
                interior.addSublayer(render(child, storage: storage, animate: animate, videoVisible: visible))
            }
            outer.addSublayer(interior)
            setShadow(style.shadow, on: outer)
            if style.shadow.enabled {
                outer.shadowPath = CGPath(roundedRect: outer.bounds, cornerWidth: style.corner, cornerHeight: style.corner, transform: nil)
            }
        } else if let style = item.text {
            let label = CATextLayer()
            label.frame = outer.bounds
            label.contentsScale = textScale
            label.isWrapped = true
            label.truncationMode = .end
            label.masksToBounds = true
            let rotates = animate && style.lines.count > 1
            let step = rotates ? TextRotation.step(elapsed: elapsed, interval: style.timing.interval) : 0
            label.string = style.attributedText(style.lines.isEmpty ? "" : style.lines[step % style.lines.count])
            outer.addSublayer(label)
            setShadow(style.shadow, on: outer)
            textLayers.append(label)
            if rotates { rotatingTexts.append(RotatingText(label: label, style: style, step: step)) }
        } else if let style = item.image {
            outer.setAffineTransform(CGAffineTransform(rotationAngle: style.rotation * .pi / 180))
            outer.contentsGravity = style.lockedAspect ? .resizeAspect : .resize
            setShadow(style.shadow, on: outer)
            if let url = storage.url(for: style.asset) {
                images[item.id] = PlacedImage(layer: outer, url: url, keepsAspect: style.lockedAspect)
            }
        } else if let style = item.video {
            outer.masksToBounds = true
            if animate, videoVisible, storage.contains(style.asset), let url = storage.url(for: style.asset) {
                let video: CardLoopVideo
                if let existing = cardVideos[item.id], existing.asset == style.asset {
                    video = existing
                } else {
                    cardVideos[item.id]?.stop()
                    let ready = ahead.videos.removeValue(forKey: item.id)
                    if ready?.asset != style.asset { ready?.stop() }
                    video = ready.flatMap { $0.asset == style.asset ? $0 : nil } ?? CardLoopVideo(asset: style.asset, url: url)
                    cardVideos[item.id] = video
                }
                usedCardVideos.insert(item.id)
                video.layer.frame = outer.bounds
                video.configure(style, pixels: pixels(outer.bounds.size))
                outer.addSublayer(video.layer)
            } else {
                outer.backgroundColor = Ink.navy.cg
                let label = CATextLayer()
                label.contentsScale = textScale
                label.alignmentMode = .center
                label.foregroundColor = Ink.white.cg
                label.fontSize = 24
                label.string = animate ? "動画を表示できません" : "ループ動画"
                label.frame = CGRect(x: 0, y: max(0, (outer.bounds.height - 30) / 2),
                                     width: outer.bounds.width, height: 30)
                outer.addSublayer(label)
                textLayers.append(label)
            }
        }
        return outer
    }

    private func setShadow(_ style: Shade, on target: CALayer) {
        guard style.enabled else { return }
        target.shadowColor = style.color.cg
        target.shadowOpacity = Float(style.opacity)
        target.shadowRadius = style.radius
        target.shadowOffset = CGSize(width: style.x, height: style.y)
    }

    private func applyTransition(_ timing: Timing, to layer: CALayer) {
        guard timing.animatedDuration > 0 else { return }
        let transition = CATransition()
        transition.type = timing.motion == .slide ? .push : .fade
        transition.subtype = .fromRight
        transition.duration = timing.animatedDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: "transition")
    }
}

struct CanvasPreview: NSViewRepresentable {
    var layout: Layout
    var page: Page?
    var storage: Storage
    var assetEpoch: Int
    var placements: [UUID: Rect] = [:]

    func makeNSView(context: Context) -> SignageSurface { SignageSurface(frame: .zero) }

    func updateNSView(_ view: SignageSurface, context: Context) {
        view.update(layout: layout, page: page, storage: storage, assetEpoch: assetEpoch, placements: placements)
    }

    static func dismantleNSView(_ view: SignageSurface, coordinator: ()) { view.stop() }
}
