import AppKit
import SwiftUI

/// Plays the draft inside the editor window with its own video, page and text timing.
@MainActor
final class DraftPreview: ObservableObject {
    private let storage: Storage
    private let playback: Playback
    private weak var surface: SignageSurface?
    private var project: Project?
    private var epoch = 0
    @Published private(set) var isActive = false
    @Published private(set) var status = PlaybackStatus()

    init(storage: Storage) {
        self.storage = storage
        playback = Playback(storage: storage)
        playback.onChange = { [weak self] in self?.render() }
    }

    func start(_ project: Project, epoch: Int, page: UUID?) {
        guard !isActive else { return }
        isActive = true
        update(project, epoch: epoch)
        playback.setOutput("下書きを再生中", isActive: true)
        if let page { playback.showPage(page) }
    }

    func update(_ project: Project, epoch: Int) {
        guard isActive else { return }
        self.project = project
        if self.epoch != epoch { playback.assetsUpdated() }
        self.epoch = epoch
        playback.setProject(project)
        render()
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        playback.setOutput("停止中", isActive: false)
        surface?.stop()
        surface = nil
        project = nil
    }

    func command(_ command: PlaybackCommand) { playback.command(command) }
    func showPage(_ id: UUID) { playback.showPage(id) }

    fileprivate func attach(_ surface: SignageSurface) {
        self.surface = surface
        render()
    }

    private func render() {
        if status != playback.status { status = playback.status }
        guard isActive, let project, let surface else { return }
        surface.update(layout: project.layout, page: playback.page, storage: storage, assetEpoch: epoch,
                       player: playback.player, animate: true, playing: playback.status.playing,
                       upcoming: playback.upcomingPages)
    }
}

struct DraftPlayer: View {
    var preview: DraftPreview

    var body: some View {
        CanvasStage(viewport: CanvasViewport()) { _ in Surface(preview: preview) }
            .accessibilityLabel("下書きの再生")
    }

    private struct Surface: NSViewRepresentable {
        var preview: DraftPreview

        func makeNSView(context: Context) -> SignageSurface {
            let surface = SignageSurface(frame: .zero)
            preview.attach(surface)
            return surface
        }

        func updateNSView(_ view: SignageSurface, context: Context) {}
        static func dismantleNSView(_ view: SignageSurface, coordinator: ()) { view.stop() }
    }
}

struct DraftPlayerControls: View {
    @ObservedObject var preview: DraftPreview
    var hasVideo: Bool
    var pageCount: Int

    var body: some View {
        HStack(spacing: 10) {
            Button("前のページ", systemImage: "chevron.left") { preview.command(.previousPage) }
                .help("前のページ").disabled(pageCount < 2)
            Button(preview.status.playing ? "一時停止" : "再開",
                   systemImage: preview.status.playing ? "pause.fill" : "play.fill") {
                preview.command(preview.status.playing ? .pause : .play)
            }
            .help(preview.status.playing ? "一時停止" : "再開")
            Button("次のページ", systemImage: "chevron.right") { preview.command(.nextPage) }
                .help("次のページ").disabled(pageCount < 2)
            if hasVideo {
                Button("次の動画", systemImage: "forward.end") { preview.command(.nextVideo) }.help("次の動画")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}
