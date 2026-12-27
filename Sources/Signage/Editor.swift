import AppKit
import SwiftUI

struct BentoEditor: View {
    @EnvironmentObject private var workspace: Workspace
    @ObservedObject var preview: DraftPreview
    var document: Document
    @ViewState private var selectedPage: UUID?
    @ViewState private var selection = Set<UUID>()
    @ViewState private var selectionAnchor: UUID?
    @ViewState private var focus = LayerFocus()
    @ViewState private var zoom = CanvasZoom()
    @AppStorage("editorSnap") private var snap = true

    private var project: Project { document.draft }
    private var page: Page? { project.pages.first { $0.id == selectedPage } ?? project.pages.first }
    private var selected: Set<UUID> { selection.intersection(page?.allLayerIDs ?? []) }
    /// The layer that single-layer controls act on.
    private var layer: Layer? { selected.count == 1 ? selected.first.flatMap { page?.layer($0) } : nil }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 205, idealWidth: 220, maxWidth: 254)
            VStack(spacing: 0) {
                canvasHeader
                Divider()
                if preview.isActive {
                    DraftPlayer(preview: preview)
                } else if let page {
                    InteractiveCanvas(page: page, layout: project.layout,
                                      selected: Binding(get: { selected }, set: { selection = $0; selectionAnchor = nil }),
                                      snap: snap, focus: focus, zoom: zoom, update: setFrames)
                } else {
                    ContentUnavailableView("Bento ページがありません", systemImage: "rectangle.portrait.slash",
                                           description: Text("ページを作成してカードや画像を配置できます。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .background {
                LayerCommands(focus: focus, hasSelection: !selected.isEmpty, copy: { copyLayers(selected) },
                              paste: pasteLayers, delete: { deleteLayers(selected) },
                              duplicate: { duplicateLayers(selected) },
                              selectAll: { selection = Set(page?.layers.map(\.id) ?? []) },
                              deselect: { selection = [] }, nudge: nudge)
            }
            Inspector(project: project, page: page, layer: layer, selected: selected, changes: Inspector.Changes(
                project: { workspace.edit($0) }, page: updatePage, layer: updateLayer,
                frame: { setFrames([$0: $1]) }
            ))
            .frame(minWidth: 292, idealWidth: 320, maxWidth: 375)
        }
        .onChange(of: document.id) { _, _ in selectedPage = nil; selection = []; zoom.viewport.fit() }
        .onChange(of: page?.id) { _, _ in selection = selected }
        .onReceive(workspace.revealPage) { id in
            guard id != page?.id else { return }
            selectedPage = id
            preview.showPage(id)
        }
        .onDisappear { preview.stop() }
        .focusedSceneValue(\.canvasZoom, preview.isActive || page == nil ? nil : zoom)
    }

    private var canvasHeader: some View {
        HStack {
            if preview.isActive {
                Label(project.pages.first { $0.id == preview.status.page }?.name ?? "下書き", systemImage: "play.rectangle.fill")
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("下書きを再生中").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                DraftPlayerControls(preview: preview, hasVideo: project.layout.video != nil, pageCount: project.pages.count)
                Divider().frame(height: 14)
                Button("編集に戻る", systemImage: "stop.fill") { preview.stop() }
                    .controlSize(.small)
                    .help("再生を終了してキャンバスの編集に戻る")
            } else {
                Label(page?.name ?? "キャンバス", systemImage: "rectangle.portrait")
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer()
                CanvasZoomControls(zoom: zoom, hasSelection: !selected.isEmpty).disabled(page == nil)
                Divider().frame(height: 14)
                Button("下書きを再生", systemImage: "play.rectangle") { workspace.previewDraft(page: page?.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("この画面で下書きの動画、ページ、テキストを再生")
                Toggle("スナップ", systemImage: "grid", isOn: $snap)
                    .toggleStyle(.button).controlSize(.small)
                    .help("8 pt グリッドとレイヤーの端・中心にスナップ。Option キーで一時解除")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            heading("ページ") {
                Button("ページを追加", systemImage: "plus", action: addPage)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(project.pages) { item in
                        row(item.name, icon: "rectangle.portrait", selected: item.id == page?.id) {
                            selectedPage = item.id
                            selection = []
                            preview.showPage(item.id)
                            focus.take()
                        }
                        .contextMenu {
                            Button("複製") { duplicatePage(item) }
                            Button("上へ移動") { reorderPage(item.id, by: -1) }
                            Button("下へ移動") { reorderPage(item.id, by: 1) }
                            Divider()
                            Button("削除", role: .destructive) { workspace.edit { $0.pages.removeAll { $0.id == item.id } } }
                        }
                        .draggable("page:\(item.id.uuidString)")
                        .dropDestination(for: String.self) { items, _ in
                            guard let source = dropped(items, kind: "page") else { return false }
                            reorderPage(source, relativeTo: item.id)
                            return true
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(minHeight: 80, idealHeight: 135, maxHeight: 170)
            Divider()
            heading("レイヤー") {
                Menu {
                    Button("カード", systemImage: "rectangle.roundedtop", action: addCard)
                    Button("カード内のテキスト", systemImage: "textformat", action: addText).disabled(selectedCard == nil)
                    Button("カード内の画像…", systemImage: "photo", action: { addImage(in: selectedCard) }).disabled(selectedCard == nil || workspace.importing)
                    Button("カード内のループ動画…", systemImage: "film", action: addCardVideo)
                        .disabled(selectedCard == nil || workspace.importing)
                    Button("キャンバス画像…", systemImage: "photo.on.rectangle", action: { addImage(in: nil) }).disabled(workspace.importing)
                } label: { Label("レイヤーを追加", systemImage: "plus") }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .fixedSize().disabled(page == nil)
            }
            ScrollView {
                if let page {
                    VStack(spacing: 3) {
                        ForEach(Array(page.layers.reversed())) { item in
                            layerRow(item, child: false, parentLocked: false)
                            ForEach(Array(item.children.reversed())) { child in
                                layerRow(child, child: true, parentLocked: item.locked)
                            }
                        }
                        if page.layers.isEmpty {
                            Text("＋ からカードや画像を追加").font(.caption)
                                .foregroundStyle(.secondary).padding(.vertical, 12)
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 13) {
                Button("前面へ", systemImage: "chevron.up") { reorderLayers(selected, .forward) }.help("前面へ")
                Button("背面へ", systemImage: "chevron.down") { reorderLayers(selected, .backward) }.help("背面へ")
                Spacer()
                Button("レイヤーを複製", systemImage: "plus.square.on.square") { duplicateLayers(selected) }
                    .help("レイヤーを複製（⌘D）")
                Button("レイヤーを削除", systemImage: "trash") { deleteLayers(selected) }.help("レイヤーを削除（Delete）")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 12).frame(height: 35)
            .disabled(page?.editable(selected).isEmpty != false)
        }
        .background(.regularMaterial)
    }

    private func heading<T: View>(_ title: String, @ViewBuilder action: () -> T) -> some View {
        HStack {
            Text(title).font(.subheadline.weight(.semibold))
            Spacer()
            action()
        }
        .padding(.horizontal, 13).frame(height: 36)
    }

    private func row(_ name: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name.isEmpty ? "名称未設定" : name, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).frame(height: 27)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    private func layerRow(_ item: Layer, child: Bool, parentLocked: Bool) -> some View {
        HStack(spacing: 5) {
            row(item.name, icon: symbol(item.kind), selected: selected.contains(item.id)) {
                selectRow(item.id)
            }
            Button(item.hidden ? "表示する" : "非表示にする", systemImage: item.hidden ? "eye.slash" : "eye") {
                update(item.id) { $0.hidden.toggle() }
            }
            .opacity(item.hidden ? 1 : 0.55)
            .disabled(parentLocked)
            Button(item.locked ? "ロックを解除" : "ロック", systemImage: item.locked ? "lock.fill" : "lock.open") {
                update(item.id) { $0.locked.toggle() }
            }
            .opacity(item.locked ? 1 : 0.4)
            .disabled(parentLocked)
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.leading, child ? 16 : 0)
        .contextMenu {
            // A menu opened on a selected row acts on the whole selection.
            let targets = selected.contains(item.id) ? selected : [item.id]
            let locked = page?.editable(targets).isEmpty != false
            Button("前面へ") { reorderLayers(targets, .forward) }.disabled(locked)
            Button("背面へ") { reorderLayers(targets, .backward) }.disabled(locked)
            Button("最前面へ") { reorderLayers(targets, .front) }.disabled(locked)
            Button("最背面へ") { reorderLayers(targets, .back) }.disabled(locked)
            Divider()
            Button("コピー") { copyLayers(targets) }
            Button("ペースト") { pasteLayers() }
            Button("複製") { duplicateLayers(targets) }.disabled(locked)
            Button("削除", role: .destructive) { deleteLayers(targets) }.disabled(locked)
        }
        .draggable(item.locked || parentLocked ? "locked" : "layer:\(item.id.uuidString)")
        .dropDestination(for: String.self) { items, _ in
            guard let source = dropped(items, kind: "layer"), let page,
                  page.parent(of: source)?.id == page.parent(of: item.id)?.id else { return false }
            updatePage { value in
                value.updateSiblings(of: source) { items in
                    moveItem(&items, source: source, target: item.id)
                }
            }
            return true
        }
    }

    private var selectedCard: UUID? {
        guard let layer else { return nil }
        let card = layer.kind == .card ? layer : page?.parent(of: layer.id)
        return card?.locked == false ? card?.id : nil
    }

    private func symbol(_ kind: LayerKind) -> String {
        switch kind {
        case .image: "photo"
        case .video: "film"
        case .card: "rectangle.roundedtop"
        case .text: "textformat"
        }
    }

    private func addPage() {
        let page = Page(name: "ページ \(project.pages.count + 1)")
        workspace.edit { $0.pages.append(page) }
        selectedPage = page.id
        selection = []
        preview.showPage(page.id)
    }

    private func duplicatePage(_ page: Page) {
        var copy = page
        copy.id = UUID()
        copy.name += " のコピー"
        copy.layers = copy.layers.map { $0.duplicated() }
        workspace.edit { value in
            let index = value.pages.firstIndex { $0.id == page.id } ?? value.pages.count - 1
            value.pages.insert(copy, at: index + 1)
        }
        selectedPage = copy.id
        selection = []
        preview.showPage(copy.id)
    }

    private func addCard() {
        let offset = Double((page?.layers.count ?? 0) % 8) * 28
        let card = Layer.card(Rect(x: offset, y: offset, width: 440, height: 300))
        updatePage { $0.layers.append(card) }
        selection = [card.id]
    }

    private func addText() {
        guard let card = selectedCard else { return }
        let item = Layer.text(Rect(x: 24, y: 24, width: 364, height: 140))
        update(card) { $0.children.append(item) }
        selection = [item.id]
    }

    private func addImage(in card: UUID?) {
        guard let pageID = page?.id else { return }
        workspace.importMedia(kind: .image) { asset in
            let ratio = asset.aspect ?? 1
            let width = min(360, 360 * ratio)
            let height = min(360, 360 / ratio)
            let item = Layer.image(Rect(x: 24, y: 24, width: max(1, width), height: max(1, height)), asset: asset)
            workspace.edit { project in
                guard let index = project.pages.firstIndex(where: { $0.id == pageID }) else { return }
                if let card { project.pages[index].updateLayer(card) { if !$0.locked { $0.children.append(item) } } }
                else { project.pages[index].layers.append(item) }
            }
            selection = [item.id]
        }
    }

    private func addCardVideo() {
        guard let cardID = selectedCard, let pageID = page?.id else { return }
        workspace.importMedia(kind: .video, multiple: false) { asset in
            var added: UUID?
            workspace.edit { project in
                guard let index = project.pages.firstIndex(where: { $0.id == pageID }) else { return }
                project.pages[index].updateLayer(cardID) { card in
                    guard card.kind == .card, !card.locked else { return }
                    let item = Layer.video(Rect(x: 0, y: 0, width: card.frame.width, height: card.frame.height), asset: asset)
                    card.children.append(item)
                    added = item.id
                }
            }
            if let added { selection = [added] }
        }
    }

    private func updatePage(_ change: (inout Page) -> Void) {
        guard let pageID = page?.id else { return }
        workspace.edit { project in
            if let index = project.pages.firstIndex(where: { $0.id == pageID }) { change(&project.pages[index]) }
        }
    }

    private func updateLayer(_ id: UUID, _ change: (inout Layer) -> Void) {
        guard page?.isLocked(id) == false else { return }
        update(id, change)
    }

    private func update(_ id: UUID, _ change: (inout Layer) -> Void) {
        updatePage { $0.updateLayer(id, change) }
    }

    private func setFrames(_ frames: [UUID: Rect]) {
        guard frames.values.allSatisfy(\.isValid) else { return }
        updatePage { page in
            for (id, frame) in frames where !page.isLocked(id) { page.updateLayer(id) { $0.frame = frame } }
        }
    }

    private func nudge(_ dx: Double, _ dy: Double) {
        guard !preview.isActive, let page else { return }
        setFrames(Dictionary(uniqueKeysWithValues: page.editable(selected).map { item in
            var frame = item.frame
            frame.x += dx
            frame.y += dy
            return (item.id, frame)
        }))
    }

    private func selectRow(_ id: UUID) {
        focus.take()
        let flags = NSEvent.modifierFlags
        let rows = page?.layers.reversed().flatMap { [$0.id] + $0.children.reversed().map(\.id) } ?? []
        if flags.contains(.shift), let anchor = selectionAnchor ?? selected.first,
           let start = rows.firstIndex(of: anchor), let end = rows.firstIndex(of: id) {
            selection = Set(rows[min(start, end)...max(start, end)])
            selectionAnchor = anchor
            return
        }
        selection = flags.contains(.command) ? selected.symmetricDifference([id]) : [id]
        selectionAnchor = id
    }

    private func copyLayers(_ ids: Set<UUID>) {
        guard let page, !ids.isEmpty else { return }
        page.clip(ids).write()
    }

    private func pasteLayers() {
        guard page != nil, let clip = LayerClip.read() else { return }
        var added: Set<UUID>?
        updatePage { added = $0.paste(clip, into: selectedCard) }
        if let added { selection = added }
        else { workspace.alert = "テキストやループ動画のペースト先になる、ロックされていないカードを選択してください。" }
    }

    private func deleteLayers(_ ids: Set<UUID>) {
        updatePage { $0.remove(ids) }
        selection.subtract(ids)
    }

    private func duplicateLayers(_ ids: Set<UUID>) {
        var added = Set<UUID>()
        updatePage { added = $0.duplicate(ids) }
        if !added.isEmpty { selection = added }
    }

    private func reorderLayers(_ ids: Set<UUID>, _ order: LayerOrder) {
        updatePage { $0.reorder(ids, order) }
    }

    private func reorderPage(_ id: UUID, by amount: Int) {
        workspace.edit { moveItem(&$0.pages, source: id, by: amount) }
    }

    private func reorderPage(_ id: UUID, relativeTo target: UUID) {
        workspace.edit { moveItem(&$0.pages, source: id, target: target) }
    }

    private func dropped(_ items: [String], kind: String) -> UUID? {
        guard let raw = items.first, raw.hasPrefix("\(kind):") else { return nil }
        return UUID(uuidString: String(raw.dropFirst(kind.count + 1)))
    }
}

func moveItem<T: Identifiable>(_ values: inout [T], source: T.ID, by amount: Int) {
    guard let index = values.firstIndex(where: { $0.id == source }) else { return }
    let destination = min(values.count - 1, max(0, index + amount))
    values.insert(values.remove(at: index), at: destination)
}

func moveItem<T: Identifiable>(_ values: inout [T], source: T.ID, target: T.ID) {
    guard let index = values.firstIndex(where: { $0.id == source }),
          let destination = values.firstIndex(where: { $0.id == target }) else { return }
    values.insert(values.remove(at: index), at: destination)
}

/// Places the portrait canvas in the editor. Draft playback always fits it, as the fitted editor does.
struct CanvasStage<Content: View>: View {
    var viewport: CanvasViewport
    @ViewBuilder var content: (Double) -> Content

    var body: some View {
        GeometryReader { proxy in
            let viewport = sized(proxy.size)
            let scale = viewport.scale
            content(scale)
                .frame(width: 1080 * scale, height: 1920 * scale)
                .clipped()
                .border(Color.primary.opacity(0.16))
                .shadow(color: .black.opacity(0.14), radius: 9, y: 3)
                .offset(x: viewport.origin.x, y: viewport.origin.y)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        // An enlarged canvas must neither cover the surrounding controls nor take their clicks.
        .clipped()
        .contentShape(Rectangle())
    }

    private func sized(_ size: CGSize) -> CanvasViewport {
        var result = viewport
        result.size = size
        return result
    }
}

private struct InteractiveCanvas: View {
    @EnvironmentObject private var workspace: Workspace
    var page: Page
    var layout: Layout
    @Binding var selected: Set<UUID>
    var snap: Bool
    var focus: LayerFocus
    @ObservedObject var zoom: CanvasZoom
    var update: ([UUID: Rect]) -> Void
    @ViewState private var drag: Drag?
    @ViewState private var marquee: Marquee?

    private struct Drag {
        var lead: UUID
        var originals: [UUID: Rect]
        var frames: [UUID: Rect]
        var resize: Bool
    }

    private struct Marquee {
        var start: CGPoint
        var rect: CGRect
        var base: Set<UUID>
    }

    private var selectionFrame: CGRect? {
        selected.compactMap { page.canvasFrame(of: $0, layout: layout)?.cg }.reduce(nil) { $0?.union($1) ?? $1 }
    }

    private var single: UUID? { selected.count == 1 ? selected.first : nil }

    var body: some View {
        CanvasStage(viewport: zoom.viewport) { scale in
            CanvasPreview(layout: layout, page: renderedPage, storage: workspace.storage,
                          assetEpoch: workspace.assetEpoch, placements: transientPlacements)
                .overlay { outlines(scale).allowsHitTesting(false) }
                .overlay {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 3)
                            .onChanged { move($0, scale: scale) }
                            .onEnded {
                                move($0, scale: scale)
                                if let drag { update(drag.frames) }
                                drag = nil
                                marquee = nil
                            })
                        .simultaneousGesture(SpatialTapGesture().onEnded { event in
                            focus.take()
                            let id = hit(CGPoint(x: event.location.x / scale, y: event.location.y / scale))
                            if extendsSelection {
                                if let id { selected.formSymmetricDifference([id]) }
                            } else {
                                selected = id.map { [$0] } ?? []
                            }
                        })
                }
        }
        .background {
            GeometryReader { proxy in
                CanvasScrolling(zoom: zoom, enabled: drag == nil && marquee == nil)
                    .onChange(of: proxy.size, initial: true) { _, size in zoom.viewport.size = size }
            }
        }
        .onChange(of: page.id) { _, _ in drag = nil; marquee = nil }
        .onChange(of: selectionFrame, initial: true) { _, frame in zoom.selection = frame }
        .onChange(of: selected) { _, _ in
            if marquee == nil, let selectionFrame { zoom.viewport.reveal(selectionFrame) }
        }
        .accessibilityLabel("Bento キャンバス")
    }

    private func outlines(_ scale: Double) -> some View {
        GeometryReader { _ in
            let page = previewPage
            ForEach(page.allLayerIDs.filter(selected.contains), id: \.self) { id in
                if let rect = page.canvasFrame(of: id, layout: layout) {
                    Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5)
                        .frame(width: rect.width * scale, height: rect.height * scale)
                        .rotationEffect(.degrees(rotation(of: id)))
                        .position(x: rect.cg.midX * scale, y: rect.cg.midY * scale)
                }
            }
            if let single, let rect = page.canvasFrame(of: single, layout: layout) {
                let handle = LayerGeometry.point(rect, x: 1, y: 1, rotation: rotation(of: single))
                Rectangle().fill(Color.accentColor).strokeBorder(.white, lineWidth: 1)
                    .frame(width: 9, height: 9)
                    .position(x: handle.x * scale, y: handle.y * scale)
            }
            if let rect = marquee?.rect {
                Rectangle().fill(Color.accentColor.opacity(0.14)).strokeBorder(Color.accentColor, lineWidth: 1)
                    .frame(width: rect.width * scale, height: rect.height * scale)
                    .position(x: rect.midX * scale, y: rect.midY * scale)
            }
        }
    }

    private var extendsSelection: Bool { !NSEvent.modifierFlags.isDisjoint(with: [.shift, .command]) }

    private var previewPage: Page {
        guard let drag else { return page }
        var preview = page
        for (id, frame) in drag.frames { preview.updateLayer(id) { $0.frame = frame } }
        return preview
    }

    private var transientPlacements: [UUID: Rect] {
        guard let drag else { return [:] }
        if drag.resize && page.layer(drag.lead)?.kind != .image { return [:] }
        return drag.frames
    }

    private var renderedPage: Page { transientPlacements.isEmpty ? previewPage : page }

    private func rotation(of id: UUID) -> Double { page.layer(id)?.image?.rotation ?? 0 }

    private func contains(_ point: CGPoint, _ id: UUID) -> Bool {
        page.canvasFrame(of: id, layout: layout).map {
            LayerGeometry.contains(point, in: $0, rotation: rotation(of: id))
        } ?? false
    }

    private func hit(_ point: CGPoint) -> UUID? {
        func contains(_ item: Layer) -> Bool {
            guard !item.hidden else { return false }
            if let card = item.card, let rect = page.canvasFrame(of: item.id, layout: layout)?.cg {
                return CGPath(roundedRect: rect, cornerWidth: min(card.corner, rect.width / 2),
                              cornerHeight: min(card.corner, rect.height / 2), transform: nil).contains(point)
            }
            return self.contains(point, item.id)
        }

        for item in page.layers.reversed() where contains(item) {
            if item.kind == .card {
                guard layout.bento.cg.contains(point) else { continue }
                if !item.locked, let child = item.children.reversed().first(where: contains) { return child.id }
            }
            return item.id
        }
        return nil
    }

    private func move(_ gesture: DragGesture.Value, scale: Double) {
        if drag == nil && marquee == nil {
            begin(at: CGPoint(x: gesture.startLocation.x / scale, y: gesture.startLocation.y / scale), scale: scale)
        }
        if let marquee {
            let end = CGPoint(x: gesture.location.x / scale, y: gesture.location.y / scale)
            let rect = CGRect(x: min(marquee.start.x, end.x), y: min(marquee.start.y, end.y),
                              width: abs(end.x - marquee.start.x), height: abs(end.y - marquee.start.y))
            self.marquee?.rect = rect
            let touched = page.layers.filter { item in
                !item.hidden && !item.locked && page.canvasFrame(of: item.id, layout: layout)?.cg.intersects(rect) == true
            }
            let result = marquee.base.union(touched.map(\.id))
            if result != selected { selected = result }
            return
        }
        guard var drag, let item = page.layer(drag.lead), let original = drag.originals[drag.lead] else { return }
        let dx = gesture.translation.width / scale
        let dy = gesture.translation.height / scale
        let snapping = snap && !NSEvent.modifierFlags.contains(.option)
        if drag.resize {
            drag.frames[drag.lead] = LayerGeometry.resize(original, dx: dx, dy: dy, rotation: item.image?.rotation ?? 0,
                                                          keepAspect: item.image?.lockedAspect == true, snap: snapping)
        } else {
            var lead = original
            lead.x += dx
            lead.y += dy
            if snapping { lead = snapped(lead, item: item, moving: Set(drag.originals.keys)) }
            // The rest of the selection follows the snapped layer, which preserves the spacing.
            for (id, start) in drag.originals {
                var frame = start
                frame.x = min(16384, max(-16384, start.x + lead.x - original.x))
                frame.y = min(16384, max(-16384, start.y + lead.y - original.y))
                drag.frames[id] = frame
            }
        }
        self.drag = drag
    }

    private func begin(at point: CGPoint, scale: Double) {
        focus.take()
        let onHandle = single.flatMap { id in page.canvasFrame(of: id, layout: layout).map { ($0, rotation(of: id)) } }.map {
            let corner = LayerGeometry.point($0, x: 1, y: 1, rotation: $1)
            return hypot(point.x - corner.x, point.y - corner.y) <= 9 / scale
        } == true
        var ids = selected
        if !onHandle && !selected.contains(where: { contains(point, $0) }) {
            ids = hit(point).map { [$0] } ?? []
            if extendsSelection, !ids.isEmpty { ids.formUnion(selected) }
        }
        let items = page.editable(ids).filter { !$0.hidden && page.parent(of: $0.id)?.hidden != true }
        guard let lead = items.last(where: { contains(point, $0.id) }) ?? items.last else {
            marquee = Marquee(start: point, rect: CGRect(origin: point, size: .zero), base: extendsSelection ? selected : [])
            return
        }
        if ids != selected { selected = ids }
        let frames = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.frame) })
        drag = Drag(lead: lead.id, originals: frames, frames: frames, resize: onHandle)
    }

    private func snapped(_ value: Rect, item: Layer, moving: Set<UUID>) -> Rect {
        var frame = value
        let parent = page.parent(of: item.id)
        let region = parent?.frame ?? (item.kind == .card ? layout.bento : Layout.canvas)
        let siblings = (parent?.children ?? page.layers)
            .filter { !moving.contains($0.id) && !$0.hidden && $0.kind == item.kind }.map(\.frame)
        let horizontal = [0, region.width / 2, region.width] + siblings.flatMap { box -> [Double] in
            [box.x, box.x + box.width / 2, box.x + box.width]
        }
        let vertical = [0, region.height / 2, region.height] + siblings.flatMap { box -> [Double] in
            [box.y, box.y + box.height / 2, box.y + box.height]
        }
        frame.x = align(frame.x, length: frame.width, guides: horizontal) ?? (frame.x / 8).rounded() * 8
        frame.y = align(frame.y, length: frame.height, guides: vertical) ?? (frame.y / 8).rounded() * 8
        return frame
    }

    private func align(_ value: Double, length: Double, guides: [Double]) -> Double? {
        let targets = guides.flatMap { [$0, $0 - length / 2, $0 - length] }
        guard let best = targets.min(by: { abs($0 - value) < abs($1 - value) }),
              abs(best - value) < 10 else { return nil }
        return best
    }
}

enum LayerGeometry {
    static func point(_ frame: Rect, x: Double, y: Double, rotation: Double) -> CGPoint {
        let offset = CGPoint(x: (x - 0.5) * frame.width, y: (y - 0.5) * frame.height)
            .applying(CGAffineTransform(rotationAngle: rotation * .pi / 180))
        return CGPoint(x: frame.cg.midX + offset.x, y: frame.cg.midY + offset.y)
    }

    static func contains(_ point: CGPoint, in frame: Rect, rotation: Double) -> Bool {
        let offset = CGPoint(x: point.x - frame.cg.midX, y: point.y - frame.cg.midY)
            .applying(CGAffineTransform(rotationAngle: -rotation * .pi / 180))
        return abs(offset.x) <= frame.width / 2 && abs(offset.y) <= frame.height / 2
    }

    static func resize(_ start: Rect, dx: Double, dy: Double, rotation: Double,
                       keepAspect: Bool, snap: Bool) -> Rect {
        let delta = CGPoint(x: dx, y: dy).applying(CGAffineTransform(rotationAngle: -rotation * .pi / 180))
        func grid(_ value: Double) -> Double { snap ? (value / 8).rounded() * 8 : value }
        var width = Double(delta.x) + start.width
        var height = Double(delta.y) + start.height
        if keepAspect {
            let ratio = start.width / start.height
            if abs(delta.y / start.height) > abs(delta.x / start.width) { width = height * ratio }
            width = min(16384, 16384 * ratio, max(1, ratio, grid(width)))
            height = width / ratio
        } else {
            width = min(16384, max(1, grid(width)))
            height = min(16384, max(1, grid(height)))
        }
        let fixedCorner = point(start, x: 0, y: 0, rotation: rotation)
        let offset = CGPoint(x: width / 2, y: height / 2)
            .applying(CGAffineTransform(rotationAngle: rotation * .pi / 180))
        return Rect(x: fixedCorner.x + offset.x - width / 2, y: fixedCorner.y + offset.y - height / 2,
                    width: width, height: height)
    }
}
