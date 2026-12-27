import AppKit
import AVFoundation
import Combine
import Foundation

enum PlaybackCommand: String, Codable, CaseIterable {
    case play, pause, nextVideo, previousPage, nextPage, startOutput, stopOutput
}

struct PlaybackStatus: Codable, Equatable {
    var output = "停止中"
    var playing = false
    var page: UUID?
    var clip: UUID?
    var message: String?
}

@MainActor
final class Playback {
    private let storage: Storage
    private(set) var player: AVPlayer?
    private var project: Project?
    private var active = false
    private var pageTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var clipObserver: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var prepared: (UUID, AVPlayerItem)?
    private var failed = Set<UUID>()
    private var videoFinished = false
    private var current: Clip?
    private(set) var page: Page?
    private(set) var status = PlaybackStatus()
    var onChange: (() -> Void)?

    private var wakeObserver: NSObjectProtocol?

    init(storage: Storage) {
        self.storage = storage
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.active, self.status.playing else { return }
                if !self.videoFinished { self.player?.play() }
                // The videos inside cards follow the surface.
                self.emit()
            }
        }
    }

    deinit {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    func setOutput(_ mode: String, isActive: Bool) {
        guard active != isActive || status.output != mode else { return }
        let wasActive = active
        active = isActive
        status.output = mode
        if wasActive != isActive {
            if isActive {
                status.playing = true
                page = project?.pages.first
                refreshPageTimer()
                ensureVideo(resetFailures: true)
            } else {
                status.playing = false
                page = nil
                pageTask?.cancel()
                pageTask = nil
                releaseVideo()
            }
        }
        emit()
    }

    func setProject(_ newValue: Project) {
        guard project != newValue else { return }
        let old = project
        project = newValue
        guard active else { return }
        let oldPage = page
        page = newValue.pages.first(where: { $0.id == oldPage?.id }) ?? newValue.pages.first
        if oldPage?.id != page?.id || oldPage?.timing != page?.timing ||
           (old?.pages.count ?? 0) < 2 || newValue.pages.count < 2 {
            refreshPageTimer()
        }
        if newValue.layout.video == nil {
            releaseVideo()
        } else if old?.playlist.items != newValue.playlist.items || old?.layout.video == nil {
            let ended = videoFinished
            forgetFailures()
            videoFinished = false
            if let current, !newValue.playlist.items.contains(current) { releaseVideo() }
            // A playlist that had ended goes on with the clips that were added after it.
            if ended, current != nil { advanceVideo(manual: false) }
            ensureVideo(resetFailures: false)
            prepareNext()
        } else if old?.playlist.loop != newValue.playlist.loop {
            if videoFinished, newValue.playlist.loop { advanceVideo(manual: false) }
            prepareNext()
        }
        updateAudio()
        emit()
    }

    func assetsUpdated() {
        guard active, current == nil, !failed.isEmpty else { return }
        videoFinished = false
        ensureVideo(resetFailures: true)
        emit()
    }

    func showPage(_ id: UUID) {
        guard active, page?.id != id, let target = project?.pages.first(where: { $0.id == id }) else { return }
        page = target
        refreshPageTimer()
        emit()
    }

    func command(_ command: PlaybackCommand) {
        guard active else { return }
        switch command {
        case .play:
            status.playing = true
            if videoFinished { releaseVideo() }
            ensureVideo(resetFailures: true)
            player?.play()
            refreshPageTimer()
        case .pause:
            status.playing = false
            player?.pause()
            refreshPageTimer()
        case .nextVideo:
            guard project?.layout.video != nil else { return }
            forgetFailures()
            if videoFinished { releaseVideo() }
            advanceVideo(manual: true)
        case .previousPage: advancePage(by: -1)
        case .nextPage: advancePage(by: 1)
        case .startOutput, .stopOutput: return
        }
        emit()
    }

    private func emit() {
        status.page = page?.id
        status.clip = current?.id
        onChange?()
    }

    /// The pages that can follow, the most likely one first.
    var upcomingPages: [Page] {
        guard let pages = project?.pages, pages.count > 1, let index = pages.firstIndex(where: { $0.id == page?.id }) else { return [] }
        let next = pages[(index + 1) % pages.count], previous = pages[(index + pages.count - 1) % pages.count]
        return next.id == previous.id ? [next] : [next, previous]
    }

    private func refreshPageTimer() {
        pageTask?.cancel()
        pageTask = nil
        guard active, status.playing, let page, (project?.pages.count ?? 0) > 1 else { return }
        pageTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(page.timing.interval)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.advancePage(by: 1)
            self.emit()
        }
    }

    private func advancePage(by adjustment: Int) {
        guard let pages = project?.pages, pages.count > 1 else { return }
        let index = pages.firstIndex { $0.id == page?.id } ?? 0
        page = pages[(index + adjustment + pages.count) % pages.count]
        refreshPageTimer()
    }

    private func ensureVideo(resetFailures: Bool) {
        guard active, project?.layout.video != nil else { return }
        if resetFailures { forgetFailures() }
        guard current == nil, !videoFinished else { return }
        advanceVideo(manual: false)
    }

    /// Lets every clip be tried again. The warning belongs to the clips that failed and goes with them.
    private func forgetFailures() {
        failed.removeAll()
        status.message = nil
    }

    private func nextCandidates(wrap: Bool) -> [Clip] {
        guard let items = project?.playlist.items, !items.isEmpty else { return [] }
        guard let current, let index = items.firstIndex(of: current) else { return items }
        return Array(items.dropFirst(index + 1)) + (wrap ? Array(items.prefix(index + 1)) : [])
    }

    private func advanceVideo(manual: Bool) {
        guard let project else { return }
        for clip in nextCandidates(wrap: manual || project.playlist.loop) where !failed.contains(clip.id) {
            guard storage.contains(clip.asset), let url = storage.url(for: clip.asset) else {
                failed.insert(clip.id)
                status.message = "素材が見つかりません。\(clip.asset.name)"
                continue
            }
            if clip.id == current?.id, let item = player?.currentItem, item.status == .readyToPlay {
                // Repeat the only clip in place. A new item would blank the screen at every loop.
                videoFinished = false
                item.seek(to: .zero, completionHandler: nil)
                if status.playing { player?.play() }
                return
            }
            let item = prepared?.0 == clip.id ? prepared?.1 : nil
            start(clip, item: item ?? AVPlayerItem(url: url))
            return
        }
        videoFinished = true
        if project.playlist.items.allSatisfy({ failed.contains($0.id) }), !failed.isEmpty {
            status.message = "再生できる動画がありません。"
        }
        // Keep the last frame of a playlist that has ended, unless that clip is the one that failed.
        if current.map({ failed.contains($0.id) }) ?? true {
            detachItem()
            player?.replaceCurrentItem(with: nil)
            current = nil
        }
    }

    private func start(_ clip: Clip, item: AVPlayerItem) {
        detachItem()
        current = clip
        videoFinished = false
        let currentPlayer = player ?? AVPlayer()
        player = currentPlayer
        item.preferredForwardBufferDuration = 3
        currentPlayer.replaceCurrentItem(with: item)
        updateAudio()
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                self.advanceVideo(manual: false)
                self.emit()
            }
        })
        notifications.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.fail(clip, item: item) }
        })
        clipObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.fail(clip, item: item) }
        }
        if status.playing { currentPlayer.play() }
        prepareNext()
    }

    private func fail(_ clip: Clip, item: AVPlayerItem) {
        guard player?.currentItem === item, failed.insert(clip.id).inserted else { return }
        status.message = "動画を再生できません。\(clip.asset.name)"
        advanceVideo(manual: false)
        emit()
    }

    private func prepareNext() {
        prepareTask?.cancel()
        prepared = nil
        guard let current, let project,
              let next = nextCandidates(wrap: project.playlist.loop).first(where: { $0.id != current.id && !failed.contains($0.id) }),
              storage.contains(next.asset), let url = storage.url(for: next.asset) else { return }
        prepareTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            guard (try? await asset.load(.isPlayable)) == true, !Task.isCancelled else { return }
            self?.prepared = (next.id, AVPlayerItem(asset: asset))
        }
    }

    private func updateAudio() {
        guard let settings = project?.playlist else { return }
        player?.volume = Float(settings.volume)
        player?.isMuted = settings.muted
    }

    private func detachItem() {
        clipObserver?.invalidate()
        clipObserver = nil
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
    }

    private func releaseVideo() {
        detachItem()
        prepareTask?.cancel()
        prepareTask = nil
        prepared = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        current = nil
        forgetFailures()
        videoFinished = false
    }
}
