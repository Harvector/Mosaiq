import AppKit
import SwiftUI

private struct PanelHeader: View {
    var title: String
    var icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .font(.title2.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 26).frame(height: 60)
    }
}

struct PlaylistEditor: View {
    @EnvironmentObject private var workspace: Workspace
    var project: Project
    @ViewState private var selection: UUID?

    private var playlist: Playlist { project.playlist }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "動画プレイリスト", icon: "play.rectangle.on.rectangle")
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    if playlist.items.isEmpty {
                        ContentUnavailableView("動画がありません", systemImage: "film",
                                               description: Text("MP4・MOV・M4V を追加して、表示の順序を設定できます。"))
                            .frame(maxHeight: .infinity)
                    } else {
                        List(selection: $selection) {
                            ForEach(Array(playlist.items.enumerated()), id: \.element.id) { index, clip in
                                HStack(spacing: 12) {
                                    Text(String(index + 1)).monospacedDigit().foregroundStyle(.secondary).frame(width: 26)
                                    Image(systemName: workspace.status.clip == clip.id ? "play.circle.fill" : "film")
                                        .foregroundStyle(workspace.status.clip == clip.id ? Color.accentColor : .secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(clip.asset.name).lineLimit(1)
                                        Text(ByteCountFormatter.string(fromByteCount: clip.asset.bytes, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if !workspace.storage.contains(clip.asset) {
                                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                            .help("素材が見つからないか受信中です")
                                    }
                                }
                                .padding(.vertical, 4).tag(clip.id)
                                .draggable(clip.id.uuidString)
                                .dropDestination(for: String.self) { items, _ in
                                    guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                                    workspace.edit { moveItem(&$0.playlist.items, source: id, target: clip.id) }
                                    return true
                                }
                                .contextMenu {
                                    Button("上へ移動") { move(clip.id, by: -1) }
                                    Button("下へ移動") { move(clip.id, by: 1) }
                                    Button("削除", role: .destructive) { remove(clip.id) }
                                }
                            }
                        }
                        .listStyle(.inset)
                        .onDeleteCommand { if let selection { remove(selection) } }
                    }
                    Divider()
                    HStack {
                        Button("動画を追加…", systemImage: "plus") {
                            workspace.importMedia(kind: .video) { asset in
                                let clip = Clip(asset: asset)
                                workspace.edit { $0.playlist.items.append(clip) }
                                selection = clip.id
                            }
                        }.disabled(workspace.importing)
                        Spacer()
                        Button("上へ移動", systemImage: "chevron.up") { if let selection { move(selection, by: -1) } }
                            .labelStyle(.iconOnly).disabled(selection == nil)
                        Button("下へ移動", systemImage: "chevron.down") { if let selection { move(selection, by: 1) } }
                            .labelStyle(.iconOnly).disabled(selection == nil)
                        Button("削除", systemImage: "trash") { if let selection { remove(selection) } }
                            .labelStyle(.iconOnly).disabled(selection == nil)
                    }
                    .padding(12)
                }
                .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)

                Form {
                    Section("全幅動画の配置") {
                        Picker("表示位置", selection: Binding(get: { project.layout.mode }, set: { mode in
                            workspace.edit { $0.layout.mode = mode }
                        })) {
                            Text("非表示（Bento のみ）").tag(LayoutMode.bento)
                            Text("画面の上").tag(LayoutMode.videoTop)
                            Text("画面の下").tag(LayoutMode.videoBottom)
                        }
                        Text("カード内に動画を配置するには、Bentoでカードを選び、レイヤーの＋から「カード内のループ動画…」を選びます。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("プレイリスト") {
                        Toggle("プレイリストをループ", isOn: setting(\.loop))
                        Toggle("ミュート", isOn: setting(\.muted))
                        LabeledContent("音量") {
                            Slider(value: setting(\.volume), in: 0...1)
                            Text(playlist.volume.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Section("公開画面の再生") { PlaybackButtons() }
                }
                .formStyle(.grouped)
                .frame(minWidth: 315, idealWidth: 365, maxWidth: 440)
            }
        }
    }

    private func setting<T>(_ key: WritableKeyPath<Playlist, T>) -> Binding<T> {
        Binding(get: { playlist[keyPath: key] }, set: { value in workspace.edit { $0.playlist[keyPath: key] = value } })
    }

    private func move(_ id: UUID, by amount: Int) {
        workspace.edit { moveItem(&$0.playlist.items, source: id, by: amount) }
    }

    private func remove(_ id: UUID) {
        workspace.edit { $0.playlist.items.removeAll { $0.id == id } }
        if selection == id { selection = nil }
    }
}

private struct PlaybackButtons: View {
    @EnvironmentObject private var workspace: Workspace

    var body: some View {
        HStack {
            Button("前のページ", systemImage: "chevron.left") { workspace.command(.previousPage) }.help("前のページ")
            Button(workspace.status.playing ? "一時停止" : "再開", systemImage: workspace.status.playing ? "pause.fill" : "play.fill") {
                workspace.command(workspace.status.playing ? .pause : .play)
            }.help(workspace.status.playing ? "一時停止" : "再開")
            Button("次のページ", systemImage: "chevron.right") { workspace.command(.nextPage) }.help("次のページ")
            Spacer()
            Button("次の動画", systemImage: "forward.end") { workspace.command(.nextVideo) }.help("次の動画")
        }
        .labelStyle(.iconOnly)
        LabeledContent("状態", value: workspace.status.output)
    }
}

struct DisplayEditor: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.scenePhase) private var phase
    @ViewState private var loginApproval = false

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "表示先と再生", icon: "display")
            Divider()
            Form {
                Section("ディスプレイ専有") {
                    Picker("表示先", selection: Binding(get: { workspace.display }, set: workspace.selectDisplay)) {
                        Text("選択してください").tag(nil as String?)
                        if let selection = workspace.display, !workspace.displays.contains(where: { $0.id == selection }) {
                            Text("再接続待ち").tag(Optional(selection))
                        }
                        ForEach(workspace.displays) { screen in Text(screen.title).tag(Optional(screen.id)).disabled(screen.mirrored) }
                    }
                    LabeledContent("状態", value: workspace.status.output)
                    HStack {
                        Button("表示開始", systemImage: "play.fill") { workspace.command(.startOutput) }
                            .buttonStyle(.borderedProminent).disabled(workspace.display == nil)
                        Button("表示停止", systemImage: "stop.fill") { workspace.command(.stopOutput) }
                    }
                    Text("専有表示には作業用と表示用のディスプレイが必要です。システムの警告、ロック画面、Spaces の遷移などは macOS が管理します。")
                        .font(.caption).foregroundStyle(.secondary)
                    if workspace.displays.contains(where: \.mirrored) {
                        Label("ミラーリングを解除してから表示先を選択してください。", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Section("公開画面") {
                    PlaybackButtons()
                    if !workspace.network.connected {
                        Button("ウィンドウでプレビュー", systemImage: "macwindow") { workspace.output.previewWindow() }
                            .disabled(workspace.output.armed)
                    }
                }
                if !workspace.network.connected {
                    Section("この Mac") {
                        Toggle("ログイン時に Mosaïq を開く", isOn: Binding(get: { workspace.loginStatus == .enabled || loginApproval }, set: { value in
                            workspace.setLogin(value)
                            loginApproval = workspace.loginStatus == .requiresApproval
                        }))
                        if loginApproval {
                            Button("ログイン項目の設定を開く…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: 790)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { loginApproval = workspace.loginStatus == .requiresApproval }
        .onChange(of: phase) { _, _ in loginApproval = workspace.loginStatus == .requiresApproval }
    }
}

struct ConnectionEditor: View {
    @EnvironmentObject private var workspace: Workspace
    @ViewState private var address = ""
    @ViewState private var port = String(Networking.port)
    @ViewState private var pin = ""
    @ViewState private var code = ""
    @ViewState private var found: UUID?
    @ViewState private var showPair = false

    private var network: Networking { workspace.network }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "ホストとリモート接続", icon: "network")
            Divider()
            HSplitView {
                hostForm.frame(minWidth: 435, maxWidth: .infinity, maxHeight: .infinity)
                controllerForm.frame(minWidth: 435, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { network.browse() }
        .sheet(isPresented: $showPair) { pairingSheet }
    }

    private var hostForm: some View {
        Form {
            Section("この Mac をホストにする") {
                Toggle("内蔵サーバー", isOn: Binding(get: { network.serving }, set: workspace.setServer))
                if let error = network.serverMessage {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if network.listening {
                    LabeledContent("状態", value: "\(network.clientCount) 台接続中")
                    LabeledContent("ポート", value: String(Networking.port))
                    if network.addresses.isEmpty {
                        Text("LAN アドレスを取得できません。Wi-Fi または Ethernet を確認してください。").foregroundStyle(.secondary)
                    }
                    ForEach(network.addresses, id: \.self) { address in
                        LabeledContent("LAN アドレス") { Text(address).monospaced().textSelection(.enabled) }
                    }
                }
            }
            if network.listening {
                Section("初回ペアリング") {
                    Text("フィンガープリントをこの画面で確認し、コントローラーに入力してください。コードは2分間、1回限り有効です。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let fingerprint = network.fingerprint {
                        Text(fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        Button("フィンガープリントをコピー", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(fingerprint, forType: .string)
                        }
                    }
                    if let pairing = network.pairing {
                        LabeledContent("ペアリングコード") {
                            Text(pairing.value).font(.title2.monospacedDigit().bold()).textSelection(.enabled)
                        }
                        LabeledContent("残り試行回数", value: String(pairing.remaining))
                    }
                    Button(network.pairing == nil ? "コードを発行" : "新しいコードを発行", systemImage: "key") {
                        network.issueCode()
                    }
                }
                Section("登録済みコントローラー") {
                    if network.clients.isEmpty { Text("登録済み端末はありません").foregroundStyle(.secondary) }
                    ForEach(network.clients) { client in
                        LabeledContent(client.name) {
                            Button("登録解除", role: .destructive) { workspace.revoke(client.id) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var controllerForm: some View {
        Form {
            Section("ホストへ接続") {
                if let status = network.controllerMessage {
                    Label(status, systemImage: network.connected ? "link" : "network").lineLimit(3)
                }
                if network.connecting || network.connected {
                    Button("切断", systemImage: "link.badge.plus") { network.disconnect() }
                }
                ForEach(network.trusted) { host in
                    LabeledContent(host.name) {
                        Button("接続") { network.connectSaved(host) }.disabled(network.connected || network.connecting)
                        Button("登録を削除", systemImage: "trash", role: .destructive) { workspace.forget(host.id) }
                            .labelStyle(.iconOnly).help("この Mac からホスト登録を削除")
                    }
                }
            }
            Section("Bonjour で見つかったホスト") {
                let hosts = network.discovered.filter { item in !network.trusted.contains { $0.id == item.id } }
                if hosts.isEmpty { Text("新しいホストは見つかっていません").foregroundStyle(.secondary) }
                ForEach(hosts) { host in
                    LabeledContent(host.name) {
                        Button("ペアリング…") { begin(host.id) }.disabled(network.connected || network.connecting)
                    }
                }
                if let error = network.browserMessage { Text(error).font(.caption).foregroundStyle(.orange) }
                Button("再検出", systemImage: "arrow.clockwise") { network.stopBrowsing(); network.browse() }
            }
            Section("手動接続") {
                Text("検出できない場合はホスト側の LAN IP で接続できます。別 VLAN、AP 分離、ファイアウォール、ローカルネットワーク権限を確認してください。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("IP アドレスでペアリング…", systemImage: "point.3.connected.trianglepath.dotted") { begin(nil) }
                    .disabled(network.connected || network.connecting)
            }
        }
        .formStyle(.grouped)
    }

    private var pairingSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("ホストとペアリング").font(.title2.weight(.semibold))
            Form {
                if found == nil {
                    TextField("LAN IP アドレス", text: $address, prompt: Text("192.168.1.20"))
                    TextField("ポート", text: $port)
                }
                TextField("フィンガープリント", text: $pin)
                    .font(.body.monospaced())
                    .help("ホストの設定画面に表示された SHA-256 フィンガープリント")
                SecureField("6桁のコード", text: $code)
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { showPair = false }.keyboardShortcut(.cancelAction)
                Button("接続") { pair() }.keyboardShortcut(.defaultAction)
                    .disabled(code.utf8.count != 6 || TLSIdentity.normalizePin(pin) == nil || (found == nil && address.isEmpty))
            }
        }
        .padding(22).frame(width: 510)
    }

    private func begin(_ id: UUID?) {
        found = id
        pin = ""
        code = ""
        showPair = true
    }

    private func pair() {
        guard let number = UInt16(port) else { workspace.alert = "ポート番号を確認してください。"; return }
        do {
            try network.connectNew(discovered: found, address: found == nil ? address : nil, port: number, pin: pin, code: code)
            showPair = false
            code = ""
            pin = ""
        } catch { workspace.alert = error.localizedDescription }
    }
}
