import SwiftUI
import UniformTypeIdentifiers

// Use the property wrapper on SDKs whose SwiftUI macro requires full Xcode.
typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct SignageApp: App {
    @StateObject private var workspace = Workspace()
    @NSApplicationDelegateAdaptor(SignageDelegate.self) private var delegate

    var body: some Scene {
        Window("Mosaïq", id: "editor") {
            EditorRoot { action in delegate.showEditor = { action(id: "editor") } }
                .environmentObject(workspace)
                .frame(minWidth: 1010, minHeight: 640)
                .task {
                    delegate.attach(workspace)
                    await workspace.load()
                }
        }
        .defaultSize(width: 1290, height: 850)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("Mosaïqについて") { AboutPanel.show() }
            }
            CommandGroup(after: .newItem) {
                Button("新規プロジェクト") { workspace.newProject() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!workspace.loaded || workspace.loadError != nil || workspace.editPending || workspace.deletingProject)
                Button("プロジェクトを開く…") { workspace.importProject() }
                    .keyboardShortcut("o")
                    .disabled(workspace.network.connected || workspace.projectTransfer != nil)
                Button("プロジェクトを ZIP で書き出す…") { workspace.exportProject() }
                    .disabled(workspace.document == nil || workspace.projectTransfer != nil)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("取り消す") { UndoCommand.perform(redo: false, in: workspace, window: NSApp.keyWindow) }
                    .keyboardShortcut("z")
                Button("やり直す") { UndoCommand.perform(redo: true, in: workspace, window: NSApp.keyWindow) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(after: .pasteboard) {
                Button("レイヤーを複製") {
                    NSApp.sendAction(#selector(LayerCommandView.duplicateLayers(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("d")
            }
            CanvasZoomCommands()
            CommandMenu("サイネージ") {
                Button("表示開始") { workspace.command(.startOutput) }
                Button("表示停止") { workspace.command(.stopOutput) }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Button("公開画面プレビュー") { workspace.output.previewWindow() }
                    .disabled(workspace.network.connected || workspace.output.armed)
                Toggle("接続情報を画面下に表示", isOn: Binding(
                    get: { workspace.output.showsFooter }, set: { workspace.output.showsFooter = $0 }
                ))
                Divider()
                Button("公開") { workspace.publish() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(workspace.document?.dirty != true || workspace.editPending)
            }
        }
        MenuBarExtra("Mosaïq", systemImage: "rectangle.portrait.on.rectangle.portrait") {
            StatusMenu()
                .environmentObject(workspace)
                .task {
                    delegate.attach(workspace)
                    await workspace.load()
                }
        }
    }
}

@MainActor
final class SignageDelegate: NSObject, NSApplicationDelegate {
    private weak var workspace: Workspace?
    private var pendingURLs: [URL] = []
    var showEditor: (() -> Void)?

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
        guard !pendingURLs.isEmpty else { return }
        workspace.openProjects(pendingURLs)
        pendingURLs.removeAll()
        showEditor?()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let workspace {
            workspace.openProjects(urls)
            showEditor?()
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    /// The signage and the server keep running from the menu bar while the editor is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace else { return .terminateNow }
        Task {
            let saved = await workspace.prepareForTermination()
            sender.reply(toApplicationShouldTerminate: saved || Self.confirmLosingChanges())
        }
        return .terminateLater
    }

    private static func confirmLosingChanges() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "変更を保存できません。"
        alert.informativeText = "このまま終了すると、保存できていない変更は失われます。ディスクの空き容量を確認してください。"
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "保存せずに終了")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private struct StatusMenu: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(workspace.playback.status.output)
        Button("表示開始") { attempt { try workspace.output.start() } }
            .disabled(workspace.output.selected == nil)
        Button("表示停止") { workspace.output.stop() }
        Menu("表示先") {
            ForEach(workspace.output.screens) { screen in
                Button {
                    attempt { try workspace.output.select(screen.id) }
                } label: {
                    if workspace.output.selected == screen.id { Label(screen.title, systemImage: "checkmark") }
                    else { Text(screen.title) }
                }
                .disabled(screen.mirrored)
            }
        }
        Toggle("接続情報を画面下に表示", isOn: Binding(
            get: { workspace.output.showsFooter }, set: { workspace.output.showsFooter = $0 }
        ))
        Divider()
        Button("編集画面を開く") { show(.layout) }
        Button("ホスト設定") { show(.connection) }
        Button("リモート接続") { workspace.network.browse(); show(.connection) }
        if workspace.network.listening {
            Text(workspace.network.footer ?? "")
            Button("ペアリングコードを発行") { workspace.network.issueCode(); show(.connection) }
            if let pairing = workspace.network.pairing { Text("ペアリングコード   \(pairing.value)") }
        }
        Divider()
        Button("Mosaïq を終了") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show(_ tab: EditorPanel) {
        workspace.editorPanel = tab
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "editor")
        Task { @MainActor in workspace.output.moveEditorClearOfOutput() }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { workspace.alert = error.localizedDescription; show(.display) }
    }
}

struct EditorRoot: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.openWindow) private var openWindow
    @ViewState private var confirmLive = false
    @ViewState private var showProjectDrop = false
    @ViewState private var deleteCandidate: ProjectItem?
    var registerOpenWindow: (OpenWindowAction) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if workspace.editorPanel == .display && workspace.loaded {
                DisplayEditor()
            } else if workspace.editorPanel == .connection && workspace.loaded {
                ConnectionEditor()
            } else if let document = workspace.document {
                if workspace.editorPanel == .playlist { PlaylistEditor(project: document.draft) }
                else { BentoEditor(preview: workspace.draftPreview, document: document) }
            } else if let error = workspace.loadError {
                ContentUnavailableView("プロジェクトを開けません", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else if workspace.loaded && (!workspace.network.connected || workspace.remote != nil) {
                ContentUnavailableView {
                    Label("プロジェクトがありません", systemImage: "folder")
                } actions: {
                    Button("新規プロジェクト") { workspace.newProject() }
                    if !workspace.network.connected {
                        Button("プロジェクトを開く…") { workspace.importProject() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("プロジェクトを読み込み中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            statusBar
        }
        .background(.background)
        .overlay {
            if showProjectDrop && !workspace.network.connected {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(6)
                    .overlay {
                        Label("ドロップしてプロジェクトを開く", systemImage: "tray.and.arrow.down")
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    }
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $showProjectDrop, perform: acceptProjectDrop)
        .onAppear { registerOpenWindow(openWindow) }
        .navigationTitle("Mosaïq")
        .toolbar {
            ToolbarItem(placement: .navigation) { projectMenu }
            ToolbarItem(placement: .principal) { panelPicker }
            ToolbarItemGroup(placement: .primaryAction) {
                if let document = workspace.document {
                    Picker("編集モード", selection: Binding(get: { document.mode }, set: changeMode)) {
                        ForEach(EditMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(workspace.editPending)
                    Button { workspace.publish() } label: {
                        Label("公開", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!document.dirty || workspace.editPending || workspace.importing)
                    .help("下書きを表示画面に反映")
                }
            }
        }
        .alert("編集モードを切り替えますか？", isPresented: $confirmLive) {
            Button("公開してライブに切替") { workspace.mode(.live, decision: .apply) }
            Button("変更を破棄", role: .destructive) { workspace.mode(.live, decision: .discard) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("未公開の下書きがあります。")
        }
        .alert("プロジェクトを削除しますか？", isPresented: Binding(
            get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }
        ), presenting: deleteCandidate) { candidate in
            Button("削除", role: .destructive) { workspace.deleteProject(candidate.id) }
            Button("キャンセル", role: .cancel) {}
        } message: { candidate in
            Text("「\(candidate.name)」を削除済みフォルダに移動します。")
        }
        .alert("Mosaïq", isPresented: Binding(get: { workspace.alert != nil }, set: { if !$0 { workspace.alert = nil } })) {
            Button("OK") { workspace.alert = nil }
        } message: {
            Text(workspace.alert ?? "")
        }
        .onChange(of: workspace.editorPanel) { _, panel in
            if panel == .connection { workspace.network.browse() }
        }
    }

    private var projectMenu: some View {
        Menu {
            ForEach(workspace.projects) { item in
                Button { workspace.selectProject(item.id) } label: {
                    if workspace.document?.id == item.id { Label(item.name, systemImage: "checkmark") }
                    else { Text(item.name) }
                }
            }
            Divider()
            Button("新規プロジェクト", systemImage: "plus") { workspace.newProject() }
            Button("プロジェクトを開く…", systemImage: "folder") { workspace.importProject() }
                .disabled(workspace.network.connected || workspace.projectTransfer != nil)
            Button("ZIP で書き出す…", systemImage: "square.and.arrow.up") { workspace.exportProject() }
                .disabled(workspace.document == nil || workspace.projectTransfer != nil)
            if let document = workspace.document {
                Divider()
                Button("このプロジェクトを削除…", systemImage: "trash", role: .destructive) {
                    deleteCandidate = ProjectItem(id: document.id, name: document.draft.name)
                }
            }
        } label: {
            Text(workspace.document?.draft.name.isEmpty == false ? workspace.document?.draft.name ?? "Mosaïq" : "Mosaïq")
                .lineLimit(1)
        }
        .disabled(!workspace.loaded || workspace.loadError != nil || workspace.editPending || workspace.deletingProject)
        .help("プロジェクトを切り替える")
    }

    private var panelPicker: some View {
        Picker("編集画面", selection: $workspace.editorPanel) {
            ForEach(EditorPanel.allCases) { panel in
                Text(panel.title).tag(panel)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            Label(workspace.status.output, systemImage: "display")
            if let info = workspace.status.message {
                Label(info, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer()
            if let transfer = workspace.projectTransfer {
                ProgressView().controlSize(.small)
                Text(transfer.status)
                Button("キャンセル") { workspace.cancelProjectTransfer() }.buttonStyle(.link)
            } else if workspace.importing {
                ProgressView().controlSize(.small)
                Text("素材を取り込み中")
                Button("キャンセル") { workspace.cancelImport() }.buttonStyle(.link)
            } else if workspace.editPending {
                ProgressView().controlSize(.small)
                Text("同期中")
            } else if workspace.document?.dirty == true {
                Label("未公開の変更", systemImage: "circle.fill").foregroundStyle(.orange)
            }
            if workspace.network.connected {
                Label("リモート", systemImage: "link")
            } else if workspace.network.listening {
                Label("ホスト · \(workspace.network.clientCount) 台接続", systemImage: "dot.radiowaves.left.and.right")
            }
            CreditLinks()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.bar)
    }

    private func acceptProjectDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !workspace.network.connected else { return false }
        return ProjectDrop.accept(providers) { workspace.openProjects($0) }
    }

    private func changeMode(_ mode: EditMode) {
        if mode == .live && workspace.document?.dirty == true { confirmLive = true }
        else { workspace.mode(mode) }
    }
}

@MainActor
final class ProjectDrop {
    static func accept(_ providers: [NSItemProvider], open: @escaping ([URL]) -> Void) -> Bool {
        let type = UTType.fileURL.identifier
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !files.isEmpty else { return false }
        let drop = ProjectDrop(count: files.count, open: open)
        for (index, file) in files.enumerated() {
            file.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in drop.receive(url, at: index) }
            }
        }
        return true
    }

    private var urls: [URL?]
    private var remaining: Int
    private let open: ([URL]) -> Void

    private init(count: Int, open: @escaping ([URL]) -> Void) {
        urls = Array(repeating: nil, count: count)
        remaining = count
        self.open = open
    }

    private func receive(_ url: URL?, at index: Int) {
        urls[index] = url
        remaining -= 1
        if remaining == 0 { open(urls.compactMap { $0 }) }
    }
}
