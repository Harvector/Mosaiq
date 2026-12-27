import AVFoundation
import QuartzCore
import VideoToolbox

/// A silent or audible clip that repeats inside a card without a gap.
@MainActor
final class CardLoopVideo {
    let asset: Asset
    let layer = AVPlayerLayer()
    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var loading: Task<Void, Never>?
    private var source: LoopSource?
    private var trimmed = true
    private var fill = false
    private var pixels = CGSize.zero
    private let target = ShrinkTarget()
    private var playing = false

    init(asset: Asset, url: URL) {
        self.asset = asset
        layer.player = player
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        loading = Task { [weak self] in
            guard let source = await LoopSource.load(url), !Task.isCancelled else { return }
            self?.begin(source)
        }
    }

    /// `pixels` is the area the video covers on screen.
    func configure(_ style: VideoStyle, pixels: CGSize) {
        player.isMuted = style.muted
        layer.videoGravity = style.fill ? .resizeAspectFill : .resizeAspect
        fill = style.fill
        if let source, source.trims(muted: style.muted) != trimmed { begin(source) }
        fit(pixels)
    }

    func fit(_ pixels: CGSize) {
        self.pixels = pixels
        // The running video reads this for its next frame. Giving its item a new composition instead can
        // freeze the picture until the end of the loop.
        target.size = source?.renderSize(covering: pixels, fill: fill)
    }

    /// Also resumes a player that the system paused, for example while the Mac was asleep.
    func setPlaying(_ value: Bool) {
        playing = value
        guard looper != nil else { return }
        if value, player.rate == 0 { player.play() }
        if !value, player.rate != 0 { player.pause() }
    }

    func stop() {
        loading?.cancel()
        playing = false
        player.pause()
        looper?.disableLooping()
        looper = nil
        source = nil
        player.removeAllItems()
        layer.player = nil
        layer.removeFromSuperlayer()
    }

    private func begin(_ source: LoopSource) {
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        self.source = source
        trimmed = source.trims(muted: player.isMuted)
        fit(pixels)
        let item = AVPlayerItem(asset: source.asset)
        item.preferredForwardBufferDuration = 2
        item.videoComposition = source.composition(target)
        looper = AVPlayerLooper(player: player, templateItem: item, timeRange: trimmed ? source.picture : .invalid)
        if playing { player.play() }
    }
}

/// What a loop needs to know about its file before it starts.
struct LoopSource: @unchecked Sendable {
    let asset: AVURLAsset
    let track: CMPersistentTrackID
    /// The part of the file that has pictures.
    let picture: CMTimeRange
    let duration: CMTime
    let frameDuration: CMTime
    /// The size of an upright frame.
    let size: CGSize
    /// Clockwise quarter turns that make a frame upright. Nil for transforms that are not quarter turns.
    let turns: Int?

    static func load(_ url: URL) async -> LoopSource? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration > .zero,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (range, natural, transform, frame) = try? await track.load(.timeRange, .naturalSize, .preferredTransform, .minFrameDuration)
        else { return nil }
        let picture = range.intersection(CMTimeRange(start: .zero, duration: duration))
        let box = CGRect(origin: .zero, size: natural).applying(transform)
        return LoopSource(asset: asset, track: track.trackID,
                          picture: picture.duration > .zero ? picture : CMTimeRange(start: .zero, duration: duration),
                          duration: duration, frameDuration: frame.isNumeric && frame > .zero ? frame : CMTime(value: 1, timescale: 60),
                          size: CGSize(width: abs(box.width), height: abs(box.height)), turns: quarterTurns(transform))
    }

    static func quarterTurns(_ transform: CGAffineTransform) -> Int? {
        let parts = [transform.a, transform.b, transform.c, transform.d]
        guard parts.allSatisfy({ abs($0 - $0.rounded()) < 0.001 }) else { return nil }
        return [[1, 0, 0, 1], [0, 1, -1, 0], [-1, 0, 0, -1], [0, -1, 1, 0]].firstIndex(of: parts.map { Int($0.rounded()) })
    }

    /// Sound that outlasts the pictures would freeze the last frame at every repeat. A short rest is always
    /// dropped. Longer sound is only dropped when nobody hears it.
    func trims(muted: Bool) -> Bool { muted || (duration - picture.end).seconds <= 1 }

    /// Nil when the video is not shrunk enough to need it.
    func renderSize(covering pixels: CGSize, fill: Bool) -> CGSize? {
        guard turns != nil, size.width > 0, size.height > 0, pixels.width > 0, pixels.height > 0 else { return nil }
        let x = pixels.width / size.width, y = pixels.height / size.height
        let scale = fill ? max(x, y) : min(x, y)
        guard scale < 0.75 else { return nil }
        func even(_ value: Double) -> Double { max(2, (value * scale / 2).rounded(.up) * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    func composition(_ target: ShrinkTarget) -> AVVideoComposition? {
        guard let turns, size.width >= 1, size.height >= 1 else { return nil }
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = ShrinkCompositor.self
        composition.renderSize = size
        composition.frameDuration = frameDuration
        composition.sourceTrackIDForFrameTiming = track
        composition.instructions = [ShrinkInstruction(track: track, duration: duration, turns: turns, target: target)]
        return composition
    }
}

/// The size that frames are shrunk to. It may change while the video runs. Nil keeps every pixel.
final class ShrinkTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CGSize?

    init(_ size: CGSize? = nil) { value = size }

    var size: CGSize? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class ShrinkInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let turns: Int
    let target: ShrinkTarget

    init(track: CMPersistentTrackID, duration: CMTime, turns: Int, target: ShrinkTarget) {
        timeRange = CMTimeRange(start: .zero, duration: duration)
        requiredSourceTrackIDs = [NSNumber(value: track)]
        self.turns = turns
        self.target = target
    }
}

/// Shrinks every frame with all of its pixels. A player layer only samples a few of them, which makes
/// fine detail jagged. Frames keep the colors of the file.
final class ShrinkCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let lock = NSLock()
    private var scaler: VTPixelTransferSession?
    private var rotator: VTPixelRotationSession?
    private var pools: [String: CVPixelBufferPool] = [:]

    private static let formats = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_32BGRA
    ]
    /// Video stores one color for four pixels. On a tiny frame that would tint thin white lines, so shrunk
    /// frames give every pixel its own.
    private static let fullColor = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    ]
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: formats, kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: formats, kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    let supportsWideColorSourceFrames = true
    let supportsHDRSourceFrames = true

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let track = request.sourceTrackIDs.first, let frame = request.sourceFrame(byTrackID: track.int32Value) else {
            request.finish(with: SignageError("動画のコマを読み込めません。"))
            return
        }
        let instruction = request.videoCompositionInstruction as? ShrinkInstruction
        let size = instruction?.target.size, turns = instruction?.turns ?? 0
        guard size != nil || turns != 0 else {
            request.finish(withComposedVideoFrame: frame)
            return
        }
        // A frame that cannot be shrunk is still better than none.
        request.finish(withComposedVideoFrame: shrink(frame, to: size ?? request.renderContext.size, turns: turns) ?? frame)
    }

    private func shrink(_ frame: CVPixelBuffer, to size: CGSize, turns: Int) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let width = Int(size.width), height = Int(size.height), sideways = turns % 2 == 1
        if scaler == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
            if let scaler {
                VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
                VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
            }
        }
        guard let scaler, let small = buffer(like: frame, width: sideways ? height : width, height: sideways ? width : height),
              VTPixelTransferSessionTransferImage(scaler, from: frame, to: small) == noErr else { return nil }
        guard turns != 0 else { return small }
        if rotator == nil { VTPixelRotationSessionCreate(nil, &rotator) }
        let rotation = [kVTRotation_0, kVTRotation_CW90, kVTRotation_180, kVTRotation_CCW90][turns]
        guard let rotator, let upright = buffer(like: frame, width: width, height: height),
              VTSessionSetProperty(rotator, key: kVTPixelRotationPropertyKey_Rotation, value: rotation) == noErr,
              VTPixelRotationSessionRotateImage(rotator, small, upright) == noErr else { return nil }
        return upright
    }

    private func buffer(like frame: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        let source = CVPixelBufferGetPixelFormatType(frame), format = Self.fullColor[source] ?? source
        let key = "\(format) \(width)x\(height)"
        if pools[key] == nil {
            if pools.count > 4 { pools.removeAll() }
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true
            ] as [CFString: Any] as CFDictionary, &pool)
            pools[key] = pool
        }
        guard let pool = pools[key] else { return nil }
        var result: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess, let result else { return nil }
        CVBufferPropagateAttachments(frame, result)
        // These describe the size of the original frame.
        CVBufferRemoveAttachment(result, kCVImageBufferCleanApertureKey)
        CVBufferRemoveAttachment(result, kCVImageBufferPixelAspectRatioKey)
        CVBufferRemoveAttachment(result, kCVImageBufferChromaLocationTopFieldKey)
        CVBufferRemoveAttachment(result, kCVImageBufferChromaLocationBottomFieldKey)
        return result
    }
}
