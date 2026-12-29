import AppKit
import Combine
import OSLog
import ServiceManagement
import UniformTypeIdentifiers

enum ProjectTransfer {
    case importing, exporting

    var status: String {
        switch self {
        case .importing: "プロジェクトを読み込み中"
        case .exporting: "プロジェクトを書き出し中"
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    let storage: Storage
    let network: Networking
    let output: DisplayOutput
    let playback: Playback
    let draftPreview: DraftPreview
    private let defaults: UserDefaults
    private let log = Logger(subsystem: "jp.signage.app", category: "workspace")

    @Published private(set) var library: [Document] = []
    @Published private(set) var local: Document?
    @Published private(set) var remote: HostSnapshot?
    @Published private(set) var loaded = false
    @Published private(set) var loadError: String?
    @Published private(set) var assetEpoch = 0
    @Published private(set) var importing = false
    @Published private(set) var editPending = false
    @Published private(set) var projectTransfer: ProjectTransfer?
    @Published private(set) var deletingProject = false
    @Published var alert: String?
    @Published var editorPanel = EditorPanel.layout

    /// Tells the editor which page an undo or redo has changed.
    let revealPage = PassthroughSubject<UUID, Never>()

    private struct HistoryKey: Hashable {
        var document: UUID
        var remote: Bool
    }

    private var histories: [HistoryKey: EditHistory] = [:]
    private var loading = false
    private var backgroundSave: Task<Void, Never>?
    private var unsaved: [UUID: Document] = [:]
    private var sequence: UInt64 = 0
    private var pendingID: UUID?
    private var pendingTimeout: Task<Void, Never>?
    private var optimistic: Document?
    private var queuedDraft: Project?
    /// What the host must still hold for the queued draft to be a continuation of it.
    private var queuedBase: Document?
    private var commands: [UUID: Task<Void, Never>] = [:]
    private var saveFailing = false
    var saveRetryDelay = Duration.seconds(10)
    private var mediaTask: Task<Void, Never>?
    private var projectTask: Task<Void, Never>?
    private var pendingProjectURLs: [URL] = []


    var document: Document? { network.connected ? optimistic ?? remote?.document : local }
    var status: PlaybackStatus { network.connected ? remote?.playback ?? PlaybackStatus() : playback.status }
    var displays: [DisplayInfo] { network.connected ? remote?.displays ?? [] : output.screens }
    var display: String? { network.connected ? remote?.selectedDisplay : output.selected }
    var projects: [ProjectItem] {
        network.connected ? remote?.projects ?? [] : library.map { ProjectItem(id: $0.id, name: $0.draft.name) }
    }

    init(storage: Storage = Storage(root: Storage.appRoot), defaults: UserDefaults = .standard,
         keychain: Keychain = Keychain()) {
        self.storage = storage
        self.defaults = defaults
        draftPreview = DraftPreview(storage: storage)
        playback = Playback(storage: storage)
        output = DisplayOutput(storage: storage, playback: playback, defaults: defaults)
        network = Networking(storage: storage, defaults: defaults, keychain: keychain)
        output.onChange = { [weak self] in self?.localRuntimeChanged() }
        playback.onChange = { [weak self] in
            self?.output.render()
            self?.localRuntimeChanged()
        }
        network.onChange = { [weak self] in self?.networkChanged() }
        network.sessionSnapshot = { [weak self] in self?.snapshot() }
        network.onSnapshot = { [weak self] value in self?.receive(value) }
        network.onResult = { [weak self] id, error in self?.answer(id, error: error) }
        network.onAsset = { [weak self] in self?.invalidateAssets() }
        network.apply = { [weak self] operation in
            guard let self else { throw SignageError("編集を利用できません。") }
            if case .remove(let id, let revision) = operation {
                try await self.removeProject(id, revision: revision)
            } else {
                try self.apply(operation)
            }
        }
    }

    func load() async {
        guard !loaded, !loading else { return }
        loading = true
        defer { loading = false; startProjectImports() }
        do {
            let (documents, rejected) = try await storage.open()
            library = documents
            if let id = defaults.string(forKey: "selectedProject").flatMap(UUID.init(uuidString:)),
               let matching = documents.first(where: { $0.id == id }) {
                activate(matching)
            } else if let first = documents.first {
                activate(first)
            } else if !defaults.bool(forKey: "initializedLibrary") {
                let sample = Document(project: .sample)
                try await storage.save(sample)
                activate(sample)
            }
            defaults.set(true, forKey: "initializedLibrary")
            if rejected > 0 { alert = "\(rejected) 件のプロジェクトを読み込めませんでした。元のファイルは保存されています。" }
            loaded = true
            output.refresh()
            if defaults.bool(forKey: "hostEnabled") { network.startServer() }
        } catch {
            log.error("Project library could not be opened")
            loadError = error.localizedDescription
            loaded = true
        }
    }

    /// Returns false when changes could not be written.
    func prepareForTermination() async -> Bool {
        cancelProjectTransfer()
        await projectTask?.value
        await flush()
        if !unsaved.isEmpty { scheduleSave(after: saveRetryDelay) }
        return unsaved.isEmpty
    }

    func flush() async {
        backgroundSave?.cancel()
        backgroundSave = nil
        await saveChanges()
    }

    func edit(_ update: (inout Project) -> Void) {
        guard let document else { return }
        var draft = document.draft
        update(&draft)
        guard draft != document.draft else { return }
        replaceDraft(of: document, with: draft)
        // A rejected edit leaves the draft as it was and has nothing to undo.
        guard self.document?.draft == draft else { return }
        histories[historyKey(document), default: EditHistory()].record(from: document.draft, to: draft)
    }

    func undo() { step { $0.undo(from: $1) } }
    func redo() { step { $0.redo(from: $1) } }

    private func historyKey(_ document: Document) -> HistoryKey {
        HistoryKey(document: document.id, remote: network.connected)
    }

    private func step(_ change: (inout EditHistory, Project) -> Project?) {
        guard let document, var history = histories[historyKey(document)] else { NSSound.beep(); return }
        guard history.matches(document.draft) else {
            histories[historyKey(document)] = nil
            alert = "別の操作でプロジェクトが変更されたため、それより前の編集には戻せません。"
            return
        }
        guard let target = change(&history, document.draft) else { NSSound.beep(); return }
        replaceDraft(of: document, with: target)
        guard self.document?.draft == target else { return }
        histories[historyKey(document)] = history
        if let page = target.pages.first(where: { page in !document.draft.pages.contains(page) }) {
            revealPage.send(page.id)
        }
    }

    private func replaceDraft(of document: Document, with draft: Project) {
        if network.connected, editPending {
            var provisional = document
            provisional.edit(draft)
            guard provisional.isValid else { alert = "設定値が範囲外です。"; return }
            if queuedDraft == nil { queuedBase = document }
            queuedDraft = draft
            optimistic = provisional
            refreshDraftPreview()
            objectWillChange.send()
            return
        }
        submit(.edit(document.id, document.revision, draft))
    }

    func mode(_ mode: EditMode, decision: Document.DraftDecision? = nil) {
        guard let document else { return }
        submit(.mode(document.id, document.revision, mode, decision))
    }

    func previewDraft(page: UUID?) {
        guard let document else { return }
        draftPreview.start(document.draft, epoch: assetEpoch, page: page)
    }

    func publish() {
        guard let document else { return }
        submit(.publish(document.id, document.revision))
    }

    func selectProject(_ id: UUID) {
        guard let document else { return }
        submit(.select(document.id, document.revision, id))
    }

    func newProject() {
        guard loaded, loadError == nil else { return }
        submit(.create(document?.id, document?.revision, "新規プロジェクト"))
    }

    func deleteProject(_ id: UUID) {
        guard let document, id == document.id, !deletingProject else { return }
        if network.connected {
            submit(.remove(id, document.revision))
        } else {
            Task {
                do { try await removeProject(id, revision: document.revision) }
                catch { alert = error.localizedDescription }
            }
        }
    }

    private func removeProject(_ id: UUID, revision: Int64) async throws {
        guard !deletingProject, let document = local, document.id == id, document.revision == revision else {
            throw SignageError("プロジェクトが変更されました。現在のプロジェクトを確認してください。")
        }
        deletingProject = true
        defer { deletingProject = false }
        try await storage.removeProject(document)
        unsaved[id] = nil
        histories[HistoryKey(document: id, remote: false)] = nil
        library.removeAll { $0.id == id }
        if local?.id == id {
            if let next = library.first {
                activate(next)
            } else {
                output.stop()
                output.project = nil
                local = nil
                defaults.removeObject(forKey: "selectedProject")
                refreshDraftPreview()
            }
        }
        network.broadcast()
    }

    func selectDisplay(_ id: String?) { submit(.display(id)) }
    func command(_ command: PlaybackCommand) { submit(.playback(command)) }

    func setServer(_ enabled: Bool) {
        defaults.set(enabled, forKey: "hostEnabled")
        if enabled { network.startServer() } else { network.stopServer() }
    }

    var loginStatus: SMAppService.Status { SMAppService.mainApp.status }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { alert = error.localizedDescription }
        objectWillChange.send()
    }

    func importMedia(kind: MediaKind, multiple: Bool? = nil, completion: @escaping (Asset) -> Void) {
        guard !importing, let document else { return }
        let documentID = document.id
        let wasRemote = network.connected
        let panel = NSOpenPanel()
        panel.allowedContentTypes = kind == .image ? [.png, .jpeg] : [.mpeg4Movie, .quickTimeMovie, UTType(filenameExtension: "m4v") ?? .movie]
        panel.allowsMultipleSelection = multiple ?? (kind == .video)
        panel.prompt = "取り込む"
        panel.begin { [weak self] result in
            guard let self, result == .OK else { return }
            let urls = panel.urls
            self.importing = true
            self.mediaTask = Task {
                defer { self.importing = false; self.mediaTask = nil }
                for url in urls {
                    do {
                        let asset = try await self.storage.importMedia(url, kind: kind)
                        try Task.checkCancellation()
                        guard self.document?.id == documentID, self.network.connected == wasRemote else {
                            throw SignageError("取り込み中に編集先が変更されました。")
                        }
                        if wasRemote { try await self.network.uploadAsset(asset) }
                        guard self.document?.id == documentID, self.network.connected == wasRemote else {
                            throw SignageError("取り込み中に編集先が変更されました。")
                        }
                        self.invalidateAssets()
                        completion(asset)
                    } catch is CancellationError { return }
                    catch { self.alert = error.localizedDescription }
                }
            }
        }
    }

    func cancelImport() { mediaTask?.cancel() }

    func importProject() {
        guard !network.connected, projectTransfer == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [ProjectArchive.projectType, .zip, ProjectArchive.legacyType]
        panel.prompt = "開く"
        panel.begin { [weak self] result in
            if result == .OK { self?.openProjects(panel.urls) }
        }
    }

    func openProjects(_ urls: [URL]) {
        guard !network.connected else {
            alert = "プロジェクトをこの Mac に読み込むには、ホストから切断してください。"
            return
        }
        let supported = urls.filter(ProjectArchive.canOpen)
        guard !supported.isEmpty else {
            alert = "Mosaïq プロジェクト（.mosaiq）、ZIP、または従来の .signageproj ファイルを選んでください。"
            return
        }
        pendingProjectURLs.append(contentsOf: supported)
        startProjectImports()
    }

    private func startProjectImports() {
        guard loaded, loadError == nil, projectTask == nil, !pendingProjectURLs.isEmpty else { return }
        projectTransfer = .importing
        projectTask = Task {
            defer { finishProjectTransfer() }
            var failures: [String] = []
            while !pendingProjectURLs.isEmpty && !Task.isCancelled {
                let url = pendingProjectURLs.removeFirst()
                let hasScope = url.startAccessingSecurityScopedResource()
                defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
                do {
                    let document = try await storage.importProject(url)
                    activate(document)
                    editorPanel = .layout
                    network.broadcast()
                } catch is CancellationError { break }
                catch {
                    failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { alert = failures.joined(separator: "\n") }
        }
    }

    func exportProject() {
        guard let document, projectTransfer == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [ProjectArchive.projectType]
        panel.isExtensionHidden = false
        let name = document.draft.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = (name.isEmpty ? "Mosaïq" : name) + ".\(ProjectArchive.projectExtension)"
        panel.prompt = "書き出す"
        panel.begin { [weak self] result in
            guard let self, result == .OK, let url = panel.url, self.projectTransfer == nil else { return }
            self.projectTransfer = .exporting
            self.projectTask = Task {
                let hasScope = url.startAccessingSecurityScopedResource()
                defer {
                    if hasScope { url.stopAccessingSecurityScopedResource() }
                    self.finishProjectTransfer()
                }
                do { try await self.storage.export(document, to: url) }
                catch is CancellationError {}
                catch { self.alert = error.localizedDescription }
            }
        }
    }

    func cancelProjectTransfer() {
        pendingProjectURLs.removeAll()
        projectTask?.cancel()
    }

    private func finishProjectTransfer() {
        projectTransfer = nil
        projectTask = nil
        startProjectImports()
    }

    func revoke(_ id: UUID) {
        do { try network.revoke(id) } catch { alert = error.localizedDescription }
    }

    func forget(_ id: UUID) {
        do { try network.forget(id) } catch { alert = error.localizedDescription }
    }

    private func submit(_ operation: Operation) {
        if network.connected {
            let id = UUID()
            let timeout = Task {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, id == pendingID || commands[id] != nil else { return }
                network.disconnect()
                alert = "ホストから操作結果を受信できませんでした。接続後に現在の状態を確認してください。"
            }
            switch operation {
            case .playback, .display:
                // These do not touch the document, so they neither wait for an edit nor hold one up.
                commands[id] = timeout
            default:
                guard !editPending else { timeout.cancel(); return }
                pendingID = id
                editPending = true
                if case .edit(_, _, let draft) = operation, var document = remote?.document {
                    document.edit(draft)
                    optimistic = document
                    refreshDraftPreview()
                }
                pendingTimeout?.cancel()
                pendingTimeout = timeout
            }
            Task {
                do { try await network.request(operation, id: id) }
                catch { answer(id, error: error.localizedDescription) }
            }
        } else {
            do { try apply(operation) } catch { alert = error.localizedDescription }
        }
    }

    private func apply(_ operation: Operation) throws {
        guard loaded, loadError == nil, !deletingProject else { throw SignageError("プロジェクトの処理が完了するまでお待ちください。") }
        func check(_ id: UUID, _ revision: Int64) throws -> Document {
            guard let document = local, document.id == id, document.revision == revision else {
                throw SignageError("ホストで別の変更がありました。最新の状態を確認してから編集し直してください。")
            }
            return document
        }
        switch operation {
        case .edit(let id, let revision, let newDraft):
            var document = try check(id, revision)
            guard newDraft.isValid else { throw SignageError("プロジェクトの設定値が範囲外です。") }
            let previous = Set(document.draft.assets)
            try validate(newDraft.assets.filter { !previous.contains($0) })
            document.edit(newDraft)
            try commit(document)
        case .mode(let id, let revision, let mode, let decision):
            var document = try check(id, revision)
            if mode == .live && decision == .apply { try validate(document.draft.assets) }
            try document.changeMode(mode, decision: decision)
            try commit(document)
        case .publish(let id, let revision):
            var document = try check(id, revision)
            try validate(document.draft.assets)
            if document.dirty {
                document.revision += 1
                document.publishDraft()
                try commit(document)
                log.info("Draft published")
            }
        case .display(let id):
            try output.select(id)
        case .playback(.startOutput):
            try output.start()
            output.moveEditorClearOfOutput()
        case .playback(.stopOutput):
            output.stop()
        case .playback(let command):
            playback.command(command)
        case .select(let id, let revision, let selected):
            _ = try check(id, revision)
            guard let entry = library.first(where: { $0.id == selected }) else {
                throw SignageError("プロジェクトが見つかりません。")
            }
            activate(entry)
            network.broadcast()
        case .create(let id, let revision, let name):
            guard local?.id == id, local?.revision == revision else {
                throw SignageError("現在のプロジェクトが変更されました。")
            }
            guard name.utf8.count <= 512, library.count < 1024 else { throw SignageError("プロジェクト名または件数が上限を超えています。") }
            try commit(Document(project: Project(name: name, pages: [Page(name: "ページ 1")])))
        case .remove:
            throw SignageError("この操作には削除の確認が必要です。")
        }
    }

    private func validate(_ assets: [Asset]) throws {
        if let asset = assets.first(where: { !storage.contains($0) }) {
            throw SignageError("素材の受信が完了していないか、ファイルが見つかりません。\(asset.name)")
        }
    }

    private func commit(_ document: Document) throws {
        guard document != local else { return }
        _ = try Storage.encode(document)
        unsaved[document.id] = document
        activate(document)
        network.broadcast()
        scheduleSave(after: .milliseconds(350))
    }

    private func scheduleSave(after delay: Duration) {
        backgroundSave?.cancel()
        backgroundSave = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await saveChanges()
            // Keep trying, for example until there is free disk space again.
            if !unsaved.isEmpty, !Task.isCancelled { scheduleSave(after: saveRetryDelay) }
        }
    }

    private func activate(_ document: Document) {
        if let index = library.firstIndex(where: { $0.id == document.id }) { library[index] = document }
        else { library.append(document) }
        local = document
        output.project = document.published
        defaults.set(document.id.uuidString, forKey: "selectedProject")
        refreshDraftPreview()
    }

    private func saveChanges() async {
        var failure: Error?
        for id in Array(unsaved.keys) {
            guard let document = unsaved[id] else { continue }
            do {
                try await storage.save(document)
                if unsaved[id]?.revision == document.revision { unsaved[id] = nil }
            } catch { failure = error }
        }
        // Report a lasting failure once, not at every attempt.
        if let failure, !saveFailing {
            log.error("Project autosave failed")
            alert = "自動保存に失敗しました。自動で保存し直します。\(failure.localizedDescription)"
        }
        saveFailing = failure != nil
    }

    private func snapshot() -> HostSnapshot? {
        guard loaded, loadError == nil else { return nil }
        sequence &+= 1
        return HostSnapshot(sequence: sequence, document: local, playback: playback.status,
                            displays: output.screens, selectedDisplay: output.selected,
                            projects: library.map { ProjectItem(id: $0.id, name: $0.draft.name) })
    }

    private func receive(_ value: HostSnapshot) {
        guard remote.map({ $0.sequence < value.sequence }) ?? true else { return }
        remote = value
        network.syncAssets(value.document?.assets ?? [])
        refreshDraftPreview()
    }

    private func answer(_ id: UUID, error: String?) {
        if let command = commands.removeValue(forKey: id) {
            command.cancel()
            if let error { alert = error }
            return
        }
        guard id == pendingID else { return }
        pendingTimeout?.cancel()
        pendingID = nil
        editPending = false
        optimistic = nil
        refreshDraftPreview()
        let latest = queuedDraft
        let base = queuedBase
        queuedDraft = nil
        queuedBase = nil
        if let error { alert = error }
        if let latest, let base, let authoritative = remote?.document {
            guard authoritative.id == base.id, authoritative.draft == base.draft else {
                if error == nil { alert = "別の端末で変更されました。続けて入力した変更は適用されていません。" }
                return
            }
            submit(.edit(authoritative.id, authoritative.revision, latest))
        }
    }

    private func localRuntimeChanged() {
        objectWillChange.send()
        if network.clientCount > 0 { network.broadcast() }
    }

    private func networkChanged() {
        output.serverFooter = network.footer
        if !network.connected {
            if editPending {
                pendingTimeout?.cancel()
                pendingID = nil
                alert = "接続が切れました。再接続後にホストの状態を確認してください。"
            }
            commands.values.forEach { $0.cancel() }
            commands.removeAll()
            optimistic = nil
            queuedDraft = nil
            queuedBase = nil
            editPending = false
            remote = nil
            refreshDraftPreview()
        }
        objectWillChange.send()
    }

    private func refreshDraftPreview() {
        if let document { draftPreview.update(document.draft, epoch: assetEpoch) }
        else { draftPreview.stop() }
    }

    private func invalidateAssets() {
        assetEpoch += 1
        output.assetEpoch = assetEpoch
        playback.assetsUpdated()
        refreshDraftPreview()
    }
}

enum EditorPanel: String, CaseIterable, Identifiable {
    case layout, playlist, display, connection

    var id: Self { self }
    var title: String {
        switch self {
        case .layout: "Bento"
        case .playlist: "動画"
        case .display: "表示先"
        case .connection: "接続"
        }
    }

}
