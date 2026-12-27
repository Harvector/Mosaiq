import AppKit
import CoreGraphics
import IOKit.pwr_mgt

struct DisplayInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var width: Int
    var height: Int
    var primary: Bool
    var mirrored: Bool

    var title: String {
        "\(name)  ·  \(width) × \(height)\(primary ? "（メイン）" : "")\(mirrored ? "（ミラーリング）" : "")"
    }
}

private final class OutputPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // Cover the whole display, including the strip AppKit reserves for the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class DisplayOutput {
    // macOS draws a menu bar on every display at the mainMenu level and its items at statusBar.
    static let panelLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    private let storage: Storage
    private let playback: Playback
    private let defaults: UserDefaults
    private var observing: NSObjectProtocol?
    private var output: NSWindow?
    private var surface: SignageSurface?
    private var currentTarget: String?
    private var assertion = IOPMAssertionID(0)
    private var windowed = false
    private var closeObserver: NSObjectProtocol?
    private(set) var screens: [DisplayInfo] = []
    private(set) var selected: String?
    private(set) var armed: Bool
    var serverFooter: String? { didSet { render() } }
    /// Whether the LAN address and client count appear at the bottom of the signage on this Mac.
    var showsFooter: Bool {
        didSet {
            guard showsFooter != oldValue else { return }
            defaults.set(showsFooter, forKey: "outputFooter")
            render()
            onChange?()
        }
    }
    var project: Project? { didSet { if let project { playback.setProject(project) }; render() } }
    var assetEpoch = 0 { didSet { render() } }
    var onChange: (() -> Void)?

    init(storage: Storage, playback: Playback, defaults: UserDefaults) {
        self.storage = storage
        self.playback = playback
        self.defaults = defaults
        selected = defaults.string(forKey: "outputDisplay")
        armed = defaults.bool(forKey: "outputArmed")
        showsFooter = defaults.object(forKey: "outputFooter") as? Bool ?? true
        screens = Self.available().map(\.0)
        observing = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    deinit {
        if let observing { NotificationCenter.default.removeObserver(observing) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        if assertion != 0 { IOPMAssertionRelease(assertion) }
    }

    func select(_ id: String?) throws {
        if let id, !screens.contains(where: { $0.id == id }) {
            throw SignageError("ディスプレイが見つかりません。")
        }
        selected = id
        defaults.set(id, forKey: "outputDisplay")
        if id == nil { stop() } else { refresh() }
    }

    func start() throws {
        guard project != nil else { throw SignageError("表示するプロジェクトを開いてください。") }
        guard selected != nil else { throw SignageError("表示先のディスプレイを選択してください。") }
        if screens.first(where: { $0.id == selected })?.mirrored == true {
            throw SignageError("ミラーリング中のディスプレイは専有できません。")
        }
        if Self.available().count == 1, screens.first?.id == selected {
            throw SignageError("専有表示には作業画面に加えて別のディスプレイが必要です。単画面ではウィンドウで確認できます。")
        }
        windowed = false
        armed = true
        defaults.set(true, forKey: "outputArmed")
        refresh()
    }

    func stop() {
        windowed = false
        armed = false
        defaults.set(false, forKey: "outputArmed")
        refresh()
    }

    func previewWindow() {
        guard project != nil else { return }
        if windowed, let output { output.makeKeyAndOrderFront(nil); return }
        stop()
        windowed = true
        let panel = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 405, height: 720),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "公開画面プレビュー"
        panel.contentAspectRatio = CGSize(width: 9, height: 16)
        panel.isReleasedWhenClosed = false
        panel.center()
        attach(panel)
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) {
            [weak self] _ in Task { @MainActor in self?.stop() }
        }
        panel.makeKeyAndOrderFront(nil)
        playback.setOutput("ウィンドウ表示中", isActive: true)
        render()
        onChange?()
    }

    func refresh() {
        let available = Self.available()
        screens = available.map(\.0)
        defer { onChange?() }
        guard !windowed else { return }
        guard armed else {
            detach()
            playback.setOutput("停止中", isActive: false)
            return
        }
        guard let (info, screen) = available.first(where: { $0.0.id == selected }) else {
            detach()
            playback.setOutput("ディスプレイの再接続待ち", isActive: false)
            return
        }
        guard !info.mirrored, available.count > 1 else {
            detach()
            playback.setOutput(info.mirrored ? "ミラーリング中" : "作業用ディスプレイの接続待ち", isActive: false)
            return
        }
        if output == nil || currentTarget != info.id {
            detach()
            let panel = OutputPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false, screen: screen)
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isMovable = false
            panel.isOpaque = true
            panel.backgroundColor = .black
            panel.hasShadow = false
            panel.level = Self.panelLevel
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            panel.setFrame(screen.frame, display: true)
            currentTarget = info.id
            attach(panel)
            panel.orderFrontRegardless()
            keepAwake()
        } else if let output, output.frame != screen.frame {
            output.setFrame(screen.frame, display: true)
        }
        playback.setOutput("\(info.name) に表示中", isActive: true)
        render()
    }

    func moveEditorClearOfOutput() {
        guard armed, let screen = Self.available().first(where: { $0.0.id != selected })?.1 else { return }
        for window in NSApp.windows where window !== output && window.isVisible && window.styleMask.contains(.titled) {
            if window.screen != screen, Self.available().first(where: { $0.0.id == selected })?.1 == window.screen {
                var origin = screen.visibleFrame.origin
                origin.x += max(0, (screen.visibleFrame.width - window.frame.width) / 2)
                origin.y += max(0, (screen.visibleFrame.height - window.frame.height) / 2)
                window.setFrameOrigin(origin)
            }
        }
    }

    func render() {
        guard let project, let surface else { return }
        surface.update(layout: project.layout, page: playback.page, storage: storage, assetEpoch: assetEpoch,
                       player: playback.player, status: showsFooter ? serverFooter : nil, animate: true, playing: playback.status.playing,
                       upcoming: playback.upcomingPages)
    }

    private func attach(_ window: NSWindow) {
        let view = SignageSurface(frame: .zero)
        window.contentView = view
        surface = view
        output = window
    }

    private func detach() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        surface?.stop()
        output?.orderOut(nil)
        output?.close()
        surface = nil
        output = nil
        currentTarget = nil
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    private func keepAwake() {
        guard assertion == 0 else { return }
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), "Signage output" as CFString, &assertion)
    }

    private static func available() -> [(DisplayInfo, NSScreen)] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(number.uint32Value)
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let value = CFUUIDCreateString(nil, uuid) as String? else { return nil }
            let width = Int((screen.frame.width * screen.backingScaleFactor).rounded())
            let height = Int((screen.frame.height * screen.backingScaleFactor).rounded())
            return (DisplayInfo(id: value, name: screen.localizedName, width: width, height: height,
                                primary: id == CGMainDisplayID(), mirrored: CGDisplayIsInMirrorSet(id) != 0), screen)
        }
    }
}
