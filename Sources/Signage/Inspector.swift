import AppKit
import SwiftUI

struct Inspector: View {
    struct Changes {
        var project: ((inout Project) -> Void) -> Void
        var page: ((inout Page) -> Void) -> Void
        var layer: (UUID, (inout Layer) -> Void) -> Void
        var frame: (UUID, Rect) -> Void
    }

    var project: Project
    var page: Page?
    var layer: Layer?
    var selected: Set<UUID>
    var changes: Changes

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("インスペクタ").font(.subheadline.weight(.semibold))
                Spacer()
                if let layer { Text(layer.kind.title).font(.caption).foregroundStyle(.secondary) }
                else if selected.count > 1 {
                    Text("\(selected.count) 個を選択").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14).frame(height: 40)
            Divider()
            Form {
                if let layer {
                    // Fields start afresh for each layer, so nothing typed for one can end up in another.
                    layerSections(layer)
                        .id(layer.id)
                        .disabled(layer.locked || page?.parent(of: layer.id)?.locked == true)
                } else if selected.count > 1 {
                    selectionSection
                } else {
                    projectSections
                }
            }
            .formStyle(.grouped)
        }
        .background(.regularMaterial)
    }

    private var selectionSection: some View {
        Section("選択したレイヤー") {
            HStack(spacing: 7) {
                Text("互いに整列")
                Spacer()
                ForEach(LayerEdge.allCases) { edge in
                    Button(edge.title, systemImage: edge.symbol) {
                        changes.page { $0.align(selected, layout: project.layout, edge) }
                    }
                    .help(edge.title)
                    if edge == .right { Divider().frame(height: 12) }
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled((page?.editable(selected).count ?? 0) < 2)
            Text("ドラッグまたは矢印キーでまとめて移動できます。⌘C・⌘X・⌘V・⌘D・Delete も選択したすべてのレイヤーに使えます。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var projectSections: some View {
        Group {
            Section("プロジェクト") {
                TextField("名前", text: projectBinding(\.name))
                Picker("レイアウト", selection: projectBinding(\.layout.mode)) {
                    ForEach(LayoutMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                color("背景色", projectBinding(\.layout.background))
                number("Bento 余白", projectBinding(\.layout.padding), 0...200, unit: "pt")
            }
            if let page {
                Section("ページ") {
                    TextField("名前", text: Binding(get: { page.name }, set: { value in changes.page { $0.name = value } }))
                    Toggle("ページ背景色", isOn: Binding(get: { page.background != nil }, set: { enabled in
                        changes.page { $0.background = enabled ? project.layout.background : nil }
                    }))
                    if let ink = page.background {
                        color("背景色", Binding(get: { ink }, set: { value in changes.page { $0.background = value } }))
                    }
                    TimingFields(timing: Binding(get: { page.timing }, set: { value in changes.page { $0.timing = value } }))
                }
                .id(page.id)
            }
        }
    }

    @ViewBuilder
    private func layerSections(_ item: Layer) -> some View {
        Section("配置") {
            TextField("名前", text: layerBinding(\.name, item))
            Grid(alignment: .leading, horizontalSpacing: 9, verticalSpacing: 7) {
                GridRow {
                    Text("X")
                    number("X", frameBinding(\.x, item), -16384...16384)
                    Text("Y")
                    number("Y", frameBinding(\.y, item), -16384...16384)
                }
                GridRow {
                    Text("幅")
                    number("幅", frameBinding(\.width, item), 1...16384)
                    Text("高さ")
                    number("高さ", frameBinding(\.height, item), 1...16384)
                }
            }
            .labelsHidden()
            HStack {
                Text("整列")
                Spacer()
                alignmentButtons(item)
            }
            number("不透明度", percentage(layerBinding(\.opacity, item)), 0...100, unit: "%")
        }
        if let style = item.card {
            Section("カード") {
                color("背景色", styleBinding(\.card, \.fill, style))
                Toggle("グラデーション", isOn: styleBinding(\.card, \.gradient, style))
                if style.gradient { color("終点の色", styleBinding(\.card, \.gradientEnd, style)) }
                number("角丸", styleBinding(\.card, \.corner, style), 0...1024, unit: "pt")
                number("枠線の幅", styleBinding(\.card, \.borderWidth, style), 0...100, unit: "pt")
                if style.borderWidth > 0 { color("枠線の色", styleBinding(\.card, \.border, style)) }
            }
            ShadowFields(shade: styleBinding(\.card, \.shadow, style))
        }
        if let style = item.text {
            Section("テキスト") {
                ForEach(style.lines.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("表示文 \(index + 1)").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("表示文を削除", systemImage: "minus.circle") {
                                edit { if $0.text?.lines.indices.contains(index) == true { $0.text?.lines.remove(at: index) } }
                            }.labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                        LineEditor(value: style.lines[index], label: "表示文 \(index + 1)") { value in
                            edit { if $0.text?.lines.indices.contains(index) == true { $0.text?.lines[index] = value } }
                        }
                        .frame(minHeight: 50, maxHeight: 85)
                        .padding(3)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    }
                }
                if style.lines.isEmpty { Text("表示文が空です").foregroundStyle(.secondary) }
                Button("表示文を追加", systemImage: "plus") {
                    edit { $0.text?.lines.append("") }
                }.disabled(style.lines.count >= 64)
                if style.lines.count > 1 { TimingFields(timing: styleBinding(\.text, \.timing, style)) }
            }
            Section("書体") {
                TextField("フォント名", text: styleBinding(\.text, \.font, style), prompt: Text("システムフォント"))
                Menu("フォントを選択") {
                    Button("システムフォント") { edit { $0.text?.font = "" } }
                    Divider()
                    ForEach(NSFontManager.shared.availableFontFamilies, id: \.self) { font in
                        Button(font) { edit { $0.text?.font = font } }
                    }
                }
                if style.fontIsMissing {
                    Label("見つからないためシステムフォントで表示", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                number("サイズ", styleBinding(\.text, \.size, style), 4...1024, unit: "pt")
                Picker("ウェイト", selection: styleBinding(\.text, \.weight, style)) {
                    ForEach(TextWeight.allCases) { weight in Text(weight.title).tag(weight) }
                }
                color("文字色", styleBinding(\.text, \.color, style))
                number("字間", styleBinding(\.text, \.tracking, style), -40...100, unit: "pt")
                number("行間", styleBinding(\.text, \.lineSpacing, style), 0...256, unit: "pt")
                Picker("揃え", selection: styleBinding(\.text, \.alignment, style)) {
                    ForEach(TextAlignment.allCases) { alignment in Text(alignment.title).tag(alignment) }
                }
            }
            ShadowFields(shade: styleBinding(\.text, \.shadow, style))
        }
        if let style = item.image {
            Section("画像") {
                LabeledContent("素材", value: style.asset.name)
                if let width = style.asset.width, let height = style.asset.height {
                    LabeledContent("元のサイズ", value: "\(width) × \(height)")
                }
                Toggle("縦横比を固定", isOn: styleBinding(\.image, \.lockedAspect, style))
                number("回転", styleBinding(\.image, \.rotation, style), -360...360, unit: "°")
            }
            ShadowFields(shade: styleBinding(\.image, \.shadow, style))
        }
        if let style = item.video {
            Section("ループ動画") {
                LabeledContent("素材", value: style.asset.name)
                Toggle("枠いっぱいに表示", isOn: styleBinding(\.video, \.fill, style))
                Toggle("ミュート", isOn: styleBinding(\.video, \.muted, style))
            }
        }
    }

    private func alignmentButtons(_ item: Layer) -> some View {
        let bounds = page?.parent(of: item.id)?.frame ?? (item.kind == .card ? project.layout.bento : Layout.canvas)
        return HStack(spacing: 7) {
            align("左端", "align.horizontal.left", item) { $0.x = 0 }
            align("左右中央", "align.horizontal.center", item) { $0.x = (bounds.width - $0.width) / 2 }
            align("右端", "align.horizontal.right", item) { $0.x = bounds.width - $0.width }
            Divider().frame(height: 12)
            align("上端", "align.vertical.top", item) { $0.y = 0 }
            align("上下中央", "align.vertical.center", item) { $0.y = (bounds.height - $0.height) / 2 }
            align("下端", "align.vertical.bottom", item) { $0.y = bounds.height - $0.height }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }

    private func align(_ title: String, _ symbol: String, _ item: Layer, adjust: @escaping (inout Rect) -> Void) -> some View {
        Button(title, systemImage: symbol) {
            var frame = item.frame
            adjust(&frame)
            changes.frame(item.id, frame)
        }
        .help(title)
    }

    /// Names the layer, because text still being typed is committed after another one has been selected.
    private func edit(_ change: (inout Layer) -> Void) {
        if let layer { changes.layer(layer.id, change) }
    }

    private func projectBinding<T>(_ key: WritableKeyPath<Project, T>) -> Binding<T> {
        Binding(get: { project[keyPath: key] }, set: { value in changes.project { $0[keyPath: key] = value } })
    }

    private func layerBinding<T>(_ key: WritableKeyPath<Layer, T>, _ item: Layer) -> Binding<T> {
        Binding(get: { item[keyPath: key] }, set: { value in edit { $0[keyPath: key] = value } })
    }

    private func styleBinding<S, T>(_ key: WritableKeyPath<Layer, S?>, _ field: WritableKeyPath<S, T>, _ style: S) -> Binding<T> {
        Binding(get: { style[keyPath: field] }, set: { value in edit { $0[keyPath: key]?[keyPath: field] = value } })
    }

    private func frameBinding(_ field: WritableKeyPath<Rect, Double>, _ item: Layer) -> Binding<Double> {
        Binding(get: { item.frame[keyPath: field] }, set: { value in
            edit { current in
                var frame = current.frame
                frame[keyPath: field] = value
                if current.image?.lockedAspect == true {
                    let ratio = current.frame.width / current.frame.height
                    if field == \Rect.width { frame.height = min(16384, max(1, value / ratio)) }
                    if field == \Rect.height { frame.width = min(16384, max(1, value * ratio)) }
                }
                current.frame = frame
            }
        })
    }
}

struct TimingFields: View {
    @Binding var timing: Timing

    var body: some View {
        number("表示時間", $timing.interval, 0.5...86400, unit: "秒")
        Picker("切替効果", selection: $timing.motion) {
            ForEach(Motion.allCases) { motion in Text(motion.title).tag(motion) }
        }
        if timing.motion != .cut { number("効果の長さ", $timing.duration, 0...30, unit: "秒", step: 0.1) }
    }
}

struct ShadowFields: View {
    @Binding var shade: Shade

    var body: some View {
        Section("影") {
            Toggle("影を表示", isOn: $shade.enabled)
            if shade.enabled {
                color("色", $shade.color)
                number("不透明度", percentage($shade.opacity), 0...100, unit: "%")
                number("ぼかし", $shade.radius, 0...128, unit: "pt")
                number("X オフセット", $shade.x, -256...256, unit: "pt")
                number("Y オフセット", $shade.y, -256...256, unit: "pt")
            }
        }
    }
}

func number(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, unit: String? = nil,
            step: Double = 1) -> some View {
    NumberField(title: title, value: value, range: range, unit: unit, step: step)
}

struct NumberField: View {
    var title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var unit: String?
    var step: Double
    @ViewState private var decrements = 0
    @ViewState private var increments = 0
    /// What is being typed. It is neither limited nor reformatted until editing ends: on the way to 12 or
    /// 0.25, a field that corrected itself at once would turn "1" or "0." into something else.
    @ViewState private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField(title, text: Binding(get: { draft ?? Self.text(value) }, set: {
                guard $0 != draft ?? Self.text(value) else { return }
                draft = $0
                if let number = Self.number($0), range.contains(number) { value = number }
            }))
            .focused($focused)
            .onSubmit(commit)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            if let unit { Text(unit).foregroundStyle(.secondary).font(.caption) }
            arrow("減らす", "chevron.left", enabled: value > range.lowerBound) { decrements += 1 }
            arrow("増やす", "chevron.right", enabled: value < range.upperBound) { increments += 1 }
        }
        .onChange(of: focused) { _, focused in if !focused { commit() } }
        // Undo, dragging and other controllers replace what was typed.
        .onChange(of: value) { _, value in
            if let number = draft.flatMap(Self.number), range.contains(number), abs(number - value) > 0.005 { draft = nil }
        }
        .onChange(of: decrements) { _, _ in step(up: false) }
        .onChange(of: increments) { _, _ in step(up: true) }
    }

    private func commit() {
        // Numbers within range were applied while typing.
        if let number = draft.flatMap(Self.number), !range.contains(number) { value = clamped(number) }
        draft = nil
    }

    private func step(up: Bool) {
        let current = draft.flatMap(Self.number).map(clamped) ?? value
        draft = nil
        value = Self.stepped(current, up: up, step: step, in: range)
    }

    private func clamped(_ number: Double) -> Double { min(range.upperBound, max(range.lowerBound, number)) }

    private static let format = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...2))

    static func text(_ value: Double) -> String { value.formatted(format) }

    static func number(_ text: String) -> Double? {
        let plain = (text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text).trimmingCharacters(in: .whitespaces)
        guard let value = try? Double(plain, format: format), value.isFinite else { return nil }
        return value
    }

    private func arrow(_ label: String, _ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            if let window = NSApp.keyWindow, window.firstResponder is NSText { window.makeFirstResponder(nil) }
            action()
        } label: {
            Image(systemName: symbol).font(.caption2.weight(.semibold))
                .frame(width: 12, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .buttonRepeatBehavior(.enabled)
        .disabled(!enabled)
        .accessibilityLabel("\(title)を\(label)")
        .help(label)
    }

    /// Moves to the next multiple of `step`, so fractional values settle on whole ones.
    static func stepped(_ value: Double, up: Bool, step: Double, in range: ClosedRange<Double>) -> Double {
        let position = value / step
        let target = up ? (position + 1e-6).rounded(.down) + 1 : (position - 1e-6).rounded(.up) - 1
        let result = (target * step * 1000).rounded() / 1000
        return min(range.upperBound, max(range.lowerBound, result))
    }
}

func color(_ title: String, _ value: Binding<Ink>) -> some View {
    ColorPicker(title, selection: Binding(get: { value.wrappedValue.swiftUI }, set: { value.wrappedValue = Ink($0) }))
}

func percentage(_ value: Binding<Double>) -> Binding<Double> {
    Binding(get: { value.wrappedValue * 100 }, set: { value.wrappedValue = $0 / 100 })
}
