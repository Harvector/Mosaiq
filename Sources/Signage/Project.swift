import Foundation

struct Rect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    var isValid: Bool {
        [x, y].allSatisfy { (-16384...16384).contains($0) } &&
        [width, height].allSatisfy { (1...16384).contains($0) }
    }
}

struct Ink: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double = 1

    static let white = Ink(red: 1, green: 1, blue: 1)
    static let black = Ink(red: 0, green: 0, blue: 0)
    static let navy = Ink(red: 0.055, green: 0.087, blue: 0.14)
    static let teal = Ink(red: 0.14, green: 0.84, blue: 0.74)
    static let slate = Ink(red: 0.14, green: 0.21, blue: 0.30)

    var isValid: Bool { [red, green, blue, alpha].allSatisfy((0...1).contains) }
}

struct Shade: Codable, Equatable {
    var enabled = false
    var color = Ink.black
    var opacity = 0.5
    var radius = 12.0
    var x = 0.0
    var y = 8.0

    var isValid: Bool {
        color.isValid && (0...1).contains(opacity) && (0...128).contains(radius) &&
        [x, y].allSatisfy((-256...256).contains)
    }
}

enum Motion: String, Codable, CaseIterable, Identifiable {
    case cut, fade, slide

    var id: Self { self }
    var title: String {
        switch self {
        case .cut: "即時"
        case .fade: "フェード"
        case .slide: "スライド"
        }
    }
}

struct Timing: Codable, Equatable {
    var interval = 8.0
    var motion = Motion.fade
    var duration = 0.35

    var animatedDuration: Double { motion == .cut ? 0 : min(duration, interval) }
    var isValid: Bool { (0.5...86400).contains(interval) && (0...30).contains(duration) }
}

enum LayoutMode: String, Codable, CaseIterable, Identifiable {
    case videoTop, videoBottom, bento

    var id: Self { self }
    var title: String {
        switch self {
        case .videoTop: "動画 上"
        case .videoBottom: "動画 下"
        case .bento: "Bento のみ"
        }
    }
}

struct Layout: Codable, Equatable {
    static let canvas = Rect(x: 0, y: 0, width: 1080, height: 1920)
    static let videoHeight = canvas.width * 9 / 16
    var mode = LayoutMode.bento
    var background = Ink.navy
    var padding = 42.0

    var video: Rect? {
        guard mode != .bento else { return nil }
        return Rect(x: 0, y: mode == .videoTop ? 0 : Self.canvas.height - Self.videoHeight,
                    width: Self.canvas.width, height: Self.videoHeight)
    }

    var bento: Rect {
        Rect(x: padding, y: padding + (mode == .videoTop ? Self.videoHeight : 0),
             width: Self.canvas.width - 2 * padding,
             height: Self.canvas.height - (video == nil ? 0 : Self.videoHeight) - 2 * padding)
    }

    var isValid: Bool { background.isValid && (0...200).contains(padding) }
}

struct CardStyle: Codable, Equatable {
    var fill = Ink.slate
    var gradient = false
    var gradientEnd = Ink.navy
    var corner = 32.0
    var border = Ink.white
    var borderWidth = 0.0
    var shadow = Shade()

    var isValid: Bool {
        fill.isValid && gradientEnd.isValid && border.isValid && shadow.isValid &&
        (0...1024).contains(corner) && (0...100).contains(borderWidth)
    }
}

enum TextAlignment: String, Codable, CaseIterable, Identifiable {
    case left, center, right

    var id: Self { self }
    var title: String {
        switch self {
        case .left: "左"
        case .center: "中央"
        case .right: "右"
        }
    }
}

enum TextWeight: String, Codable, CaseIterable, Identifiable {
    case regular, medium, semibold, bold, heavy

    var id: Self { self }
    var title: String {
        switch self {
        case .regular: "標準"
        case .medium: "ミディアム"
        case .semibold: "セミボールド"
        case .bold: "ボールド"
        case .heavy: "ヘビー"
        }
    }
}

struct TextStyle: Codable, Equatable {
    var lines = ["テキスト"]
    var font = ""
    var size = 56.0
    var weight = TextWeight.regular
    var color = Ink.white
    var tracking = 0.0
    var lineSpacing = 0.0
    var alignment = TextAlignment.left
    var shadow = Shade()
    var timing = Timing(interval: 5)

    var isValid: Bool {
        lines.count <= 64 && lines.allSatisfy { $0.utf8.count <= 8192 } &&
        font.utf8.count <= 256 && (4...1024).contains(size) && color.isValid &&
        (-40...100).contains(tracking) && (0...256).contains(lineSpacing) &&
        shadow.isValid && timing.isValid
    }
}

enum MediaKind: String, Codable, CaseIterable {
    case image, video

    var title: String { self == .image ? "画像" : "動画" }
}

struct Asset: Codable, Equatable, Identifiable, Hashable {
    static let maxBytes: Int64 = 8 * 1024 * 1024 * 1024
    static let maxImageBytes: Int64 = 128 * 1024 * 1024
    var id: String
    var name: String
    var kind: MediaKind
    var ext: String
    var bytes: Int64
    var width: Int?
    var height: Int?

    var filename: String { "\(id).\(ext)" }
    var aspect: Double? {
        guard let width, let height, height > 0 else { return nil }
        return Double(width) / Double(height)
    }

    var isValid: Bool {
        let extensions = kind == .image ? ["png", "jpg", "jpeg"] : ["mp4", "mov", "m4v"]
        return id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && extensions.contains(ext) && !name.isEmpty && name.utf8.count <= 1024
            && (1...(kind == .image ? Self.maxImageBytes : Self.maxBytes)).contains(bytes)
            && [width, height].allSatisfy { $0.map((1...32768).contains) ?? true }
    }
}

struct ImageStyle: Codable, Equatable {
    var asset: Asset
    var rotation = 0.0
    var lockedAspect = true
    var shadow = Shade()

    var isValid: Bool {
        asset.kind == .image && asset.isValid && (-360...360).contains(rotation) && shadow.isValid
    }
}

struct VideoStyle: Codable, Equatable {
    var asset: Asset
    var fill = false
    var muted = true

    var isValid: Bool { asset.kind == .video && asset.isValid }
}

enum LayerKind: String, Codable {
    case card, text, image, video

    var title: String {
        switch self {
        case .card: "カード"
        case .text: "テキスト"
        case .image: "画像"
        case .video: "ループ動画"
        }
    }
}

struct Layer: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var kind: LayerKind
    var frame: Rect
    var hidden = false
    var locked = false
    var opacity = 1.0
    var card: CardStyle?
    var text: TextStyle?
    var image: ImageStyle?
    var video: VideoStyle?
    var children: [Layer] = []

    static func card(_ frame: Rect, name: String = "カード", style: CardStyle = CardStyle(),
                     children: [Layer] = []) -> Self {
        Layer(name: name, kind: .card, frame: frame, card: style, children: children)
    }

    static func text(_ frame: Rect, name: String = "テキスト", style: TextStyle = TextStyle()) -> Self {
        Layer(name: name, kind: .text, frame: frame, text: style)
    }

    static func image(_ frame: Rect, asset: Asset) -> Self {
        Layer(name: asset.name, kind: .image, frame: frame, image: ImageStyle(asset: asset))
    }

    static func video(_ frame: Rect, asset: Asset) -> Self {
        Layer(name: asset.name, kind: .video, frame: frame, video: VideoStyle(asset: asset))
    }

    func isValid(child: Bool) -> Bool {
        guard frame.isValid, name.utf8.count <= 512, (0...1).contains(opacity) else { return false }
        switch kind {
        case .card:
            return !child && card?.isValid == true && text == nil && image == nil && video == nil &&
                children.count <= 128 && children.allSatisfy { $0.isValid(child: true) }
        case .text:
            return child && text?.isValid == true && card == nil && image == nil && video == nil && children.isEmpty
        case .image:
            return image?.isValid == true && card == nil && text == nil && video == nil && children.isEmpty
        case .video:
            return child && video?.isValid == true && card == nil && text == nil && image == nil && children.isEmpty
        }
    }

    var usedAssets: [Asset] {
        let media = image?.asset ?? video?.asset
        return (media.map { [$0] } ?? []) + children.flatMap(\.usedAssets)
    }

    func duplicated() -> Layer {
        var copy = self
        copy.id = UUID()
        copy.children = children.map { $0.duplicated() }
        return copy
    }
}

struct Page: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var background: Ink?
    var timing = Timing()
    var layers: [Layer] = []

    var isValid: Bool {
        let ids = layers.flatMap { [$0.id] + $0.children.map(\.id) }
        return name.utf8.count <= 512 && timing.isValid && background?.isValid != false &&
            layers.count <= 128 && Set(ids).count == ids.count &&
            layers.allSatisfy { $0.isValid(child: false) }
    }

    func layer(_ id: UUID) -> Layer? {
        for item in layers {
            if item.id == id { return item }
            if let child = item.children.first(where: { $0.id == id }) { return child }
        }
        return nil
    }

    func parent(of id: UUID) -> Layer? {
        layers.first { $0.children.contains { $0.id == id } }
    }

    func canvasFrame(of id: UUID, layout: Layout) -> Rect? {
        guard let layer = layer(id) else { return nil }
        var frame = layer.frame
        if let parent = parent(of: id) {
            frame.x += parent.frame.x + layout.bento.x
            frame.y += parent.frame.y + layout.bento.y
        } else if layer.kind == .card {
            frame.x += layout.bento.x
            frame.y += layout.bento.y
        }
        return frame
    }

    mutating func updateLayer(_ id: UUID, _ update: (inout Layer) -> Void) {
        if let index = layers.firstIndex(where: { $0.id == id }) {
            update(&layers[index])
        } else if let parent = layers.firstIndex(where: { $0.children.contains { $0.id == id } }),
                  let index = layers[parent].children.firstIndex(where: { $0.id == id }) {
            update(&layers[parent].children[index])
        }
    }

    mutating func updateSiblings(of id: UUID, _ update: (inout [Layer]) -> Void) {
        if let parent = layers.firstIndex(where: { $0.children.contains { $0.id == id } }) {
            update(&layers[parent].children)
        } else {
            update(&layers)
        }
    }
}

struct Clip: Codable, Equatable, Identifiable {
    var id = UUID()
    var asset: Asset
}

struct Playlist: Codable, Equatable {
    var items: [Clip] = []
    var loop = true
    var volume = 0.7
    var muted = true

    var isValid: Bool {
        items.count <= 512 && Set(items.map(\.id)).count == items.count &&
        (0...1).contains(volume) &&
        items.allSatisfy { $0.asset.kind == .video && $0.asset.isValid }
    }
}

struct Project: Codable, Equatable {
    var name = "Untitled"
    var layout = Layout()
    var pages: [Page] = []
    var playlist = Playlist()

    var isValid: Bool {
        name.utf8.count <= 512 && layout.isValid && playlist.isValid && pages.count <= 128 &&
        Set(pages.map(\.id)).count == pages.count && pages.allSatisfy(\.isValid)
    }

    var assets: [Asset] { pages.flatMap { $0.layers.flatMap(\.usedAssets) } + playlist.items.map(\.asset) }

    static var sample: Self {
        func label(_ name: String, _ value: String, _ x: Double, _ y: Double,
                   _ width: Double, _ height: Double, _ size: Double,
                   _ weight: TextWeight = .regular, _ color: Ink = .white) -> Layer {
            .text(Rect(x: x, y: y, width: width, height: height), name: name,
                  style: TextStyle(lines: [value], size: size, weight: weight, color: color))
        }

        let welcome = Layer.card(Rect(x: 0, y: 0, width: 996, height: 650),
                                 name: "ようこそ",
                                 style: CardStyle(fill: Ink(red: 0.08, green: 0.26, blue: 0.28),
                                                  gradient: true, gradientEnd: .navy, corner: 48),
                                 children: [
                                    label("種別", "EVENT GUIDE", 54, 43, 870, 90, 37, .semibold, .teal),
                                    label("見出し", "本日のご案内", 50, 156, 880, 210, 111, .bold),
                                    label("案内", "受付はエントランスにございます。", 54, 455, 875, 120, 45)
                                 ])
        let reception = Layer.card(Rect(x: 0, y: 674, width: 480, height: 350), name: "受付", children: [
            label("見出し", "受付", 38, 36, 406, 100, 52, .semibold, .teal),
            label("時刻", "10:00", 36, 151, 410, 140, 91, .bold)
        ])
        let program = Layer.card(Rect(x: 504, y: 674, width: 492, height: 350), name: "開場", children: [
            label("見出し", "開場", 38, 36, 415, 100, 52, .semibold, .teal),
            label("時刻", "10:30", 36, 151, 420, 140, 91, .bold)
        ])
        let information = Layer.card(Rect(x: 0, y: 1048, width: 996, height: 310), name: "会場", children: [
            label("見出し", "会場", 44, 36, 870, 90, 44, .semibold, .teal),
            label("場所", "1F  メインホール", 42, 135, 880, 120, 74, .bold)
        ])
        let support = Layer.card(Rect(x: 0, y: 1382, width: 996, height: 310),
                                 name: "お問い合わせ", style: CardStyle(fill: Ink(red: 0.09, green: 0.16, blue: 0.22)),
                                 children: [
                                    label("種別", "INFORMATION", 44, 36, 870, 84, 40, .semibold, .teal),
                                    label("案内", "お困りの際は受付へ。", 42, 125, 880, 125, 64, .semibold)
                                 ])
        return Project(name: "イベント案内",
                       pages: [Page(name: "ご案内", layers: [welcome, reception, program, information, support])])
    }
}

enum EditMode: String, Codable, CaseIterable, Identifiable {
    case live, preview

    var id: Self { self }
    var title: String { self == .live ? "ライブ" : "プレビュー" }
}

struct Document: Codable, Equatable, Identifiable {
    static let schema = 1
    static let maxEncodedBytes = 2 * 1024 * 1024
    var schemaVersion = schema
    var id = UUID()
    var revision: Int64 = 0
    var publishedRevision: Int64 = 0
    var mode: EditMode = .preview
    var draft: Project
    var published: Project

    init(project: Project) {
        draft = project
        published = project
    }

    var dirty: Bool { draft != published }

    var isValid: Bool {
        schemaVersion == Self.schema && revision >= 0 && revision < Int64.max &&
            (0...revision).contains(publishedRevision) && draft.isValid && published.isValid &&
            (mode != .live || !dirty)
    }

    var assets: [Asset] {
        var seen = Set<String>()
        return (draft.assets + published.assets).filter { seen.insert($0.filename).inserted }
    }

    mutating func edit(_ project: Project) {
        guard draft != project else { return }
        revision += 1
        draft = project
        if mode == .live { publishDraft() }
    }

    mutating func publishDraft() {
        published = draft
        publishedRevision = revision
    }

    enum DraftDecision: String, Codable { case apply, discard }

    mutating func changeMode(_ requested: EditMode, decision: DraftDecision?) throws {
        guard requested != mode else { return }
        guard requested != .live || !dirty || decision != nil else {
            throw SignageError("未公開の変更を適用するか破棄してください。")
        }
        revision += 1
        if requested == .live && dirty {
            if decision == .discard { draft = published }
            else { publishDraft() }
        }
        mode = requested
    }
}

struct SignageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
