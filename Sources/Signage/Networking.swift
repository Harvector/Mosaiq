import Darwin
import Foundation
import Network
import SystemConfiguration

struct DiscoveredHost: Identifiable {
    var id: UUID
    var name: String
    var endpoint: NWEndpoint
}

@MainActor
final class Networking {
    nonisolated static let port: UInt16 = 47321
    static let service = "_signage-v1._tcp"
    private static let socketQueue = DispatchQueue(label: "jp.signage.network")

    struct Transfer {
        var id: UUID
        var ticket: UUID
        var asset: Asset
    }

    @MainActor private final class Peer {
        let link: WireLink
        var clientID: UUID?
        var incoming: Transfer?
        var outgoing: (UUID, Task<Void, Never>)?
        var timeout: Task<Void, Never>?
        var requests: [Date] = []
        var pendingSnapshot: HostSnapshot?
        var pushing: Task<Void, Never>?

        init(_ link: WireLink) { self.link = link }
    }

    private struct Target {
        var discovered: UUID?
        var address: String?
        var port: UInt16
        var pin: String
        var host: TrustedHost?
        var code: String?
    }

    private struct Upload {
        var id: UUID
        var asset: Asset
        var completion: CheckedContinuation<Void, Error>
        var task: Task<Void, Never>?
    }

    let id: UUID
    let name: String
    private let storage: Storage
    private let keychain: Keychain
    private var identity: TLSIdentity?
    private var listener: NWListener?
    private var serverRetry: Task<Void, Never>?
    private var browser: NWBrowser?
    private var monitor: NWPathMonitor?
    private var dynamicStore: SCDynamicStore?
    private var peers: [UUID: Peer] = [:]
    private var controller: WireLink?
    private var target: Target?
    private var retry: Task<Void, Never>?
    private var controllerTimeout: Task<Void, Never>?
    private var pairingTimeout: Task<Void, Never>?
    private var failures = 0
    private var upload: Upload?
    private var download: Transfer?
    private var downloads: [Asset] = []
    private var rejectedAssets = Set<String>()
    private var requestedDownload: (UUID, Asset)?
    private var clientsRead = false
    private var hostsRead = false
    private(set) var clients: [ClientCredential] = []
    private(set) var trusted: [TrustedHost] = []
    private(set) var discovered: [DiscoveredHost] = []
    private(set) var addresses: [String] = []
    private(set) var pairing: PairingCode?
    private(set) var listening = false
    private(set) var boundPort: UInt16?
    private(set) var serving = false
    private(set) var browsing = false
    private(set) var connected = false
    private(set) var connecting = false
    private(set) var serverMessage: String?
    private(set) var controllerMessage: String?
    private(set) var browserMessage: String?
    private var activeHost: UUID?
    var fingerprint: String? { identity?.fingerprint }
    var clientCount: Int { peers.values.filter { $0.clientID != nil }.count }
    var footer: String? {
        guard listening else { return nil }
        return "\(addresses.first ?? "LAN アドレス未取得")  |  \(clientCount == 0 ? "クライアント未接続" : "クライアント \(clientCount) 台接続中")"
    }

    var onChange: (() -> Void)?
    var onSnapshot: ((HostSnapshot) -> Void)?
    var onResult: ((UUID, String?) -> Void)?
    var onAsset: (() -> Void)?
    var sessionSnapshot: (() -> HostSnapshot?)?
    var apply: ((Operation) async throws -> Void)?

    init(storage: Storage, defaults: UserDefaults, keychain: Keychain = Keychain(),
         name: String? = nil, id: UUID? = nil) {
        self.storage = storage
        self.keychain = keychain
        self.name = name ?? Host.current().localizedName ?? "Mosaïq"
        self.id = id ?? defaults.string(forKey: "installationID").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(self.id.uuidString, forKey: "installationID")
        do { try readClients() } catch {
            serverMessage = "登録済み端末を読み込めません。\(error.localizedDescription)"
        }
        do { try readHosts() } catch {
            controllerMessage = "登録済みホストを読み込めません。\(error.localizedDescription)"
        }
    }

    // Registrations that could not be read must be read again before a change replaces the saved list.
    private func readClients() throws {
        guard !clientsRead else { return }
        if let data = try keychain.read("clients") { clients = try JSONDecoder().decode([ClientCredential].self, from: data) }
        clientsRead = true
    }

    private func readHosts() throws {
        guard !hostsRead else { return }
        if let data = try keychain.read("hosts") { trusted = try JSONDecoder().decode([TrustedHost].self, from: data) }
        hostsRead = true
    }

    private func saveClients(_ change: ([ClientCredential]) -> [ClientCredential]) throws {
        try readClients()
        let updated = change(clients)
        try keychain.write(JSONEncoder().encode(updated), to: "clients")
        clients = updated
    }

    private func saveHosts(_ change: ([TrustedHost]) -> [TrustedHost]) throws {
        try readHosts()
        let updated = change(trusted)
        try keychain.write(JSONEncoder().encode(updated), to: "hosts")
        trusted = updated
    }

    func startServer(port: UInt16 = Networking.port) {
        guard listener == nil else { return }
        serverRetry?.cancel()
        serverRetry = nil
        do {
            let identity = try TLSIdentity.load(in: keychain, host: id)
            self.identity = identity
            guard let port = NWEndpoint.Port(rawValue: port) else { throw SignageError("無効なポートです。") }
            let server = try NWListener(using: TLSIdentity.parameters(identity: identity), on: port)
            listener = server
            server.service = NWListener.Service(name: name, type: Self.service,
                                                txtRecord: NWTXTRecord(["id": id.uuidString]))
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        self.listening = true
                        self.boundPort = server.port?.rawValue
                        self.serverMessage = nil
                        self.updateAddresses()
                    case .waiting(let error):
                        self.listening = false
                        self.serverMessage = error.localizedDescription
                    case .failed(let error):
                        self.stopServer()
                        self.serverMessage = "\(error.localizedDescription) まもなく自動で再開します。"
                        self.restartServer(port: port.rawValue)
                    default:
                        break
                    }
                    self.onChange?()
                }
            }
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            serving = true
            serverMessage = nil
            server.start(queue: Self.socketQueue)
            observeAddresses()
        } catch {
            serverMessage = error.localizedDescription
        }
        onChange?()
    }

    private func restartServer(port: UInt16) {
        serving = true
        serverRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.startServer(port: port)
        }
    }

    func stopServer() {
        serverRetry?.cancel()
        serverRetry = nil
        serverMessage = nil
        listener?.cancel()
        listener = nil
        monitor?.cancel()
        monitor = nil
        if let dynamicStore { SCDynamicStoreSetDispatchQueue(dynamicStore, nil) }
        dynamicStore = nil
        serving = false
        listening = false
        boundPort = nil
        pairing = nil
        pairingTimeout?.cancel()
        pairingTimeout = nil
        for peer in Array(peers.values) { peer.link.close() }
        peers.removeAll()
        addresses = []
        onChange?()
    }

    func issueCode() {
        guard listening else { return }
        pairing = .issue()
        pairingTimeout?.cancel()
        pairingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            self?.pairing = nil
            self?.onChange?()
        }
        onChange?()
    }

    func revoke(_ id: UUID) throws {
        try saveClients { $0.filter { $0.id != id } }
        for peer in Array(peers.values) where peer.clientID == id { peer.link.close("端末の登録が解除されました。") }
        onChange?()
    }

    func forget(_ id: UUID) throws {
        try saveHosts { $0.filter { $0.id != id } }
        if activeHost == id || target?.host?.id == id { disconnect() }
        onChange?()
    }

    func browse() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: "local."), using: .tcp)
        self.browser = browser
        browsing = true
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .waiting(let error), .failed(let error):
                    // A failed browser never recovers, so let the next attempt create a new one.
                    if case .failed = state { self.stopBrowsing() }
                    self.browserMessage = "Bonjour を利用できません。ローカルネットワーク権限や Wi-Fi を確認してください。\(error.localizedDescription)"
                case .ready:
                    self.browserMessage = nil
                default:
                    break
                }
                self.onChange?()
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                var hosts: [UUID: DiscoveredHost] = [:]
                for result in results {
                    guard case .bonjour(let record) = result.metadata, let raw = record["id"],
                          let id = UUID(uuidString: raw), id != self.id,
                          case .service(let name, _, _, _) = result.endpoint else { continue }
                    hosts[id] = DiscoveredHost(id: id, name: name, endpoint: result.endpoint)
                }
                self.discovered = hosts.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self.onChange?()
            }
        }
        browser.start(queue: Self.socketQueue)
        onChange?()
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
        browsing = false
        discovered = []
        browserMessage = nil
        onChange?()
    }

    func connectSaved(_ host: TrustedHost) {
        browse()
        begin(Target(discovered: host.id, address: host.manualAddress, port: host.port, pin: host.pin, host: host))
    }

    func connectNew(discovered: UUID?, address: String?, port: UInt16, pin: String, code: String) throws {
        let address = address?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pin = TLSIdentity.normalizePin(pin), code.utf8.count == 6,
              code.utf8.allSatisfy({ (48...57).contains($0) }),
              discovered != nil || (address.map { Self.numericAddress($0) && $0.utf8.count <= 128 } ?? false), port > 0 else {
            throw SignageError("IP アドレス、ポート、6桁コード、ホストのフィンガープリントを確認してください。")
        }
        begin(Target(discovered: discovered, address: address, port: port, pin: pin, code: code))
    }

    func disconnect() {
        target = nil
        retry?.cancel()
        retry = nil
        controllerTimeout?.cancel()
        controllerTimeout = nil
        let link = controller
        controller = nil
        connected = false
        connecting = false
        activeHost = nil
        link?.close()
        cleanupController()
        controllerMessage = nil
        onChange?()
    }

    func broadcast() {
        guard let snapshot = sessionSnapshot?() else { return }
        for peer in peers.values where peer.clientID != nil {
            peer.pendingSnapshot = snapshot
            guard peer.pushing == nil else { continue }
            peer.pushing = Task { [weak peer] in
                guard let peer else { return }
                defer { peer.pushing = nil }
                while !Task.isCancelled, let next = peer.pendingSnapshot {
                    peer.pendingSnapshot = nil
                    do { try await peer.link.send(.snapshot(next)) }
                    catch { peer.link.close(error.localizedDescription); return }
                }
            }
        }
    }

    func request(_ operation: Operation, id: UUID) async throws {
        guard connected, let controller else { throw SignageError("ホストに接続されていません。") }
        try await controller.send(.request(id, operation))
    }

    func uploadAsset(_ asset: Asset) async throws {
        guard connected, let link = controller, upload == nil else {
            throw SignageError("接続中の素材転送が完了するまでお待ちください。")
        }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                upload = Upload(id: id, asset: asset, completion: continuation)
                Task {
                    do { try await link.send(.offer(id, asset)) }
                    catch { self.finishUpload(id, error: error) }
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in
                self?.finishUpload(id, error: CancellationError())
                try? await link.send(.cancel(id))
            }
        })
    }

    func syncAssets(_ assets: [Asset]) {
        downloads = assets.filter { !rejectedAssets.contains($0.filename) && !storage.contains($0) }
        startDownload()
    }

    private func accept(_ connection: NWConnection) {
        guard serving, peers.count < 16, Self.isLAN(connection.endpoint) || Self.isOnLink(connection.endpoint) else { connection.cancel(); return }
        let peerID = UUID()
        let link = WireLink(connection)
        let peer = Peer(link)
        peers[peerID] = peer
        peer.timeout = Task { [weak link] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { link?.close("認証がタイムアウトしました。") }
        }
        link.onMessage = { [weak self, weak peer] message in
            guard let self, let peer else { return }
            try await self.hostMessage(message, peer: peer)
        }
        link.onClose = { [weak self] _ in self?.removePeer(peerID) }
        link.start()
    }

    private func removePeer(_ id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.timeout?.cancel()
        peer.pushing?.cancel()
        peer.outgoing?.1.cancel()
        if let incoming = peer.incoming { Task { await storage.cancel(incoming.ticket) } }
        if peer.clientID != nil { onChange?() }
    }

    private func hostMessage(_ message: WireMessage, peer: Peer) async throws {
        if peer.clientID == nil {
            try await authenticate(message, peer: peer)
            return
        }
        guard peer.clientID.map({ id in clients.contains { $0.id == id } }) == true else { peer.link.close(); return }
        switch message {
        case .request(let id, let operation):
            let now = Date()
            peer.requests.removeAll { now.timeIntervalSince($0) > 1 }
            // Slow a busy controller down instead of losing its edits.
            if peer.requests.count >= 24 { try await Task.sleep(for: .milliseconds(42)) }
            peer.requests.append(now)
            let errorMessage: String?
            do {
                guard let apply else { throw SignageError("プロジェクトを読み込んでいます。") }
                try await apply(operation)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            if let snapshot = sessionSnapshot?() { try await peer.link.send(.snapshot(snapshot)) }
            try await peer.link.send(.answer(id, errorMessage))
        case .offer(let id, let asset):
            guard peer.incoming == nil else { try await peer.link.send(.assetStatus(id, .failed, "既に素材転送中です。")); return }
            do {
                guard asset.isValid else { throw SignageError("素材情報が無効です。") }
                if storage.contains(asset) {
                    try await peer.link.send(.assetStatus(id, .done, nil))
                } else {
                    let ticket = try await storage.begin(asset)
                    guard !peer.link.closed else { await storage.cancel(ticket); return }
                    peer.incoming = Transfer(id: id, ticket: ticket, asset: asset)
                    try await peer.link.send(.assetStatus(id, .ready, nil))
                }
            } catch {
                try await peer.link.send(.assetStatus(id, .failed, error.localizedDescription))
            }
        // Data that was already on its way when a transfer ended is dropped.
        case .data(let id, let data):
            guard let incoming = peer.incoming, incoming.id == id else { return }
            do { try await storage.append(data, to: incoming.ticket) }
            catch {
                peer.incoming = nil
                await storage.cancel(incoming.ticket)
                try await peer.link.send(.assetStatus(id, .failed, error.localizedDescription))
            }
        case .end(let id):
            guard let incoming = peer.incoming, incoming.id == id else { return }
            peer.incoming = nil
            do {
                try await storage.finish(incoming.ticket)
                onAsset?()
                try await peer.link.send(.assetStatus(id, .done, nil))
            } catch {
                try await peer.link.send(.assetStatus(id, .failed, error.localizedDescription))
            }
        case .fetch(let id, let filename):
            guard peer.outgoing == nil,
                  let asset = sessionSnapshot?()?.document?.assets.first(where: { $0.filename == filename }),
                  storage.contains(asset) else {
                try await peer.link.send(.assetStatus(id, .failed, "ホストに素材がありません。"))
                return
            }
            peer.outgoing = (id, Task { [weak peer, storage] in
                guard let peer else { return }
                defer { if peer.outgoing?.0 == id { peer.outgoing = nil } }
                do { try await streamAsset(asset, id: id, storage: storage, link: peer.link) }
                catch { try? await peer.link.send(.assetStatus(id, .failed, error.localizedDescription)) }
            })
        case .cancel(let id):
            if let incoming = peer.incoming, incoming.id == id {
                peer.incoming = nil
                await storage.cancel(incoming.ticket)
            }
            if peer.outgoing?.0 == id {
                peer.outgoing?.1.cancel()
                peer.outgoing = nil
            }
        default:
            throw SignageError("ホストの受信操作が無効です。")
        }
    }

    private func authenticate(_ message: WireMessage, peer: Peer) async throws {
        guard case .authenticate(let client, let label, let code, let token) = message,
              !label.isEmpty, label.utf8.count <= 256, client != id else {
            try await peer.link.send(.reject("認証情報が無効です。"))
            peer.link.close()
            return
        }
        try readClients()
        var issued: String?
        if let token, token.utf8.count == 44, clients.contains(where: { $0.id == client && $0.token == token }) {
            // The saved bearer credential is carried only inside pinned TLS.
        } else if token == nil, let code, code.utf8.count == 6,
                  clients.count < 32 || clients.contains(where: { $0.id == client }), pairing?.accept(code) == true {
            let secret = try TLSIdentity.randomBytes(32).base64EncodedString()
            try saveClients { $0.filter { $0.id != client } + [ClientCredential(id: client, name: label, token: secret)] }
            issued = secret
            pairing = nil
        } else {
            if pairing?.remaining == 0 { pairing = nil }
            onChange?()
            try await peer.link.send(.reject("認証に失敗しました。コードまたは端末登録を確認してください。"))
            peer.link.close()
            return
        }
        for existing in Array(peers.values) where existing !== peer && existing.clientID == client {
            existing.link.close()
        }
        peer.clientID = client
        peer.timeout?.cancel()
        try await peer.link.send(.session(id, name, issued))
        if let snapshot = sessionSnapshot?() { try await peer.link.send(.snapshot(snapshot)) }
        onChange?()
    }

    private func begin(_ target: Target) {
        disconnect()
        self.target = target
        failures = 0
        openController()
    }

    private func openController() {
        guard let target, controller == nil else { return }
        if target.discovered != nil { browse() }
        let found = discovered.first { $0.id == target.discovered }?.endpoint
        let direct = target.address.flatMap { address in
            NWEndpoint.Port(rawValue: target.port).map { NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: $0) }
        }
        let endpoint = failures.isMultiple(of: 2) ? (found ?? direct) : (direct ?? found)
        guard let endpoint else {
            controllerMessage = "ホストの再検出を待っています。ネットワークと Bonjour を確認してください。"
            if target.host != nil { scheduleRetry() } else { self.target = nil }
            onChange?()
            return
        }
        let link = WireLink(NWConnection(to: endpoint, using: TLSIdentity.parameters(fingerprint: target.pin)))
        controller = link
        connecting = true
        controllerMessage = "ホストへ接続中…"
        link.onReady = { [weak self, weak link] in
            guard let self, let link else { return }
            Task {
                do { try await link.send(.authenticate(self.id, self.name, target.code, target.host?.token)) }
                catch { link.close(error.localizedDescription) }
            }
        }
        link.onMessage = { [weak self, weak link] message in
            guard let self, let link, self.controller === link else { return }
            try await self.controllerMessage(message, link: link)
        }
        link.onClose = { [weak self, weak link] message in
            guard let self, let link, self.controller === link else { return }
            self.controller = nil
            self.controllerTimeout?.cancel()
            self.connected = false
            self.connecting = false
            self.activeHost = nil
            self.cleanupController()
            self.controllerMessage = message ?? "接続が切断されました。"
            if self.target?.host != nil { self.scheduleRetry() }
            else { self.target = nil }
            self.onChange?()
        }
        link.onWaiting = { [weak self] error in
            self?.controllerMessage = "接続待ち。\(error)"
            self?.onChange?()
        }
        controllerTimeout = Task { [weak link] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { link?.close("ホスト認証がタイムアウトしました。") }
        }
        link.start()
        onChange?()
    }

    private func controllerMessage(_ message: WireMessage, link: WireLink) async throws {
        switch message {
        case .session(let hostID, let name, let token):
            guard !connected, var target,
                  target.discovered == nil || target.discovered == hostID,
                  hostID != id, name.utf8.count <= 256,
                  let credential = token ?? target.host?.token, credential.utf8.count == 44 else {
                self.target = nil
                throw SignageError("ホストの認証情報が一致しません。")
            }
            let host = TrustedHost(id: hostID, name: name, pin: target.pin, token: credential,
                                   manualAddress: target.address, port: target.port)
            try saveHosts { $0.filter { $0.id != hostID } + [host] }
            target.host = host
            target.discovered = hostID
            target.code = nil
            self.target = target
            activeHost = hostID
            controllerTimeout?.cancel()
            connected = true
            connecting = false
            failures = 0
            controllerMessage = "\(name) に接続中"
            onChange?()
        case .reject(let reason):
            target = nil
            link.close(reason)
        case .snapshot(let snapshot):
            guard connected, snapshot.isValid else { throw SignageError("ホストの状態データが無効です。") }
            onSnapshot?(snapshot)
        case .answer(let id, let error):
            guard connected else { throw SignageError("ホストが認証されていません。") }
            onResult?(id, error)
        case .assetStatus(let id, let stage, let error):
            guard connected else { throw SignageError("ホストが認証されていません。") }
            handleAssetStatus(id, stage, error, link: link)
        case .data(let id, let data):
            guard connected, let (requested, asset) = requestedDownload, requested == id else { return }
            do {
                if download == nil {
                    let ticket = try await storage.begin(asset)
                    guard controller === link else { await storage.cancel(ticket); return }
                    download = Transfer(id: id, ticket: ticket, asset: asset)
                }
                guard let download else { return }
                try await storage.append(data, to: download.ticket)
            } catch {
                // Keep the connection: the asset can be missing here while the host is still operated.
                failDownload(asset, error.localizedDescription)
                try await link.send(.cancel(id))
            }
        case .end(let id):
            guard connected, let download, download.id == id else { return }
            self.download = nil
            do {
                try await storage.finish(download.ticket)
                onAsset?()
            } catch {
                rejectedAssets.insert(download.asset.filename)
                controllerMessage = error.localizedDescription
                onChange?()
            }
            requestedDownload = nil
            startDownload()
        default:
            throw SignageError("受信したコントローラー操作が無効です。")
        }
    }

    private func handleAssetStatus(_ id: UUID, _ stage: WireMessage.Stage, _ error: String?, link: WireLink) {
        if let pending = upload, pending.id == id {
            switch stage {
            case .ready:
                guard pending.task == nil else { return }
                upload?.task = Task {
                    do { try await streamAsset(pending.asset, id: id, storage: storage, link: link) }
                    catch {
                        finishUpload(id, error: error)
                        try? await link.send(.cancel(id))
                    }
                }
            case .done:
                finishUpload(id, error: nil)
            case .failed:
                finishUpload(id, error: SignageError(error ?? "素材転送に失敗しました。"))
            }
        } else if let (requested, asset) = requestedDownload, requested == id, stage == .failed {
            failDownload(asset, error ?? "ホストから素材を取得できません。")
        }
    }

    private func failDownload(_ asset: Asset, _ message: String) {
        if let download { Task { await storage.cancel(download.ticket) } }
        download = nil
        requestedDownload = nil
        rejectedAssets.insert(asset.filename)
        controllerMessage = message
        onChange?()
        startDownload()
    }

    private func finishUpload(_ id: UUID, error: Error?) {
        guard let upload, upload.id == id else { return }
        self.upload = nil
        if let error {
            upload.task?.cancel()
            upload.completion.resume(throwing: error)
        } else {
            upload.completion.resume()
        }
    }

    private func scheduleRetry() {
        guard retry == nil, target?.host != nil else { return }
        failures = min(failures + 1, 8)
        let seconds = min(30, 1 << (failures - 1))
        connecting = true
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.retry = nil
            self.openController()
        }
    }

    private func cleanupController() {
        if let upload { finishUpload(upload.id, error: SignageError("素材転送中に接続が終了しました。")) }
        if let download { Task { await storage.cancel(download.ticket) } }
        download = nil
        requestedDownload = nil
        downloads = []
        rejectedAssets = []
    }

    private func startDownload() {
        guard connected, let controller, requestedDownload == nil,
              let asset = downloads.first(where: { !rejectedAssets.contains($0.filename) && !storage.contains($0) }) else { return }
        let id = UUID()
        requestedDownload = (id, asset)
        Task {
            do { try await controller.send(.fetch(id, asset.filename)) }
            catch { controller.close(error.localizedDescription) }
        }
    }

    private func observeAddresses() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.updateAddresses() }
        }
        monitor.start(queue: Self.socketQueue)
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        dynamicStore = SCDynamicStoreCreate(nil, "Signage LAN" as CFString, { _, _, info in
            guard let info else { return }
            let network = Unmanaged<Networking>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor [weak network] in network?.updateAddresses() }
        }, &context)
        if let dynamicStore {
            let patterns = ["State:/Network/Global/IPv[46]", "State:/Network/Service/.*/IPv[46]"]
            SCDynamicStoreSetNotificationKeys(dynamicStore, nil, patterns as CFArray)
            SCDynamicStoreSetDispatchQueue(dynamicStore, Self.socketQueue)
        }
        updateAddresses()
    }

    private func updateAddresses() {
        guard serving else { return }
        let updated = Self.lanAddresses()
        guard updated != addresses else { return }
        addresses = updated
        onChange?()
    }

    private static func numericAddress(_ value: String) -> Bool {
        let base = value.split(separator: "%", maxSplits: 1).first.map(String.init) ?? value
        return IPv4Address(base) != nil || IPv6Address(base) != nil
    }

    private static func isLAN(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let ip):
            let b = Array(ip.rawValue)
            return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) ||
                (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        case .ipv6(let ip):
            return ip.isLoopback || ip.isLinkLocal || ip.rawValue.first.map { $0 & 0xfe == 0xfc } == true
        case .name:
            return false
        @unknown default:
            return false
        }
    }

    /// Global addresses are common with IPv6 at home. Accept them only from a network this Mac is attached to.
    static func isOnLink(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let remote: [UInt8]
        let family: Int32
        switch host {
        case .ipv4(let ip): (remote, family) = (Array(ip.rawValue), AF_INET)
        case .ipv6(let ip): (remote, family) = (Array(ip.rawValue), AF_INET6)
        default: return false
        }
        func bytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
            // The system shortens netmasks. Bytes past sa_len are zero.
            let (offset, count) = family == AF_INET ? (4, 4) : (8, 16)
            let raw = UnsafeRawBufferPointer(start: address, count: Int(address.pointee.sa_len))
            return (offset..<offset + count).map { $0 < raw.count ? raw[$0] : 0 }
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return false }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0.pointee.ifa_next }).contains { item in
            let info = item.pointee
            guard info.ifa_flags & UInt32(IFF_UP) != 0, info.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = info.ifa_addr, let netmask = info.ifa_netmask,
                  Int32(address.pointee.sa_family) == family else { return false }
            let mask = bytes(netmask)
            return mask.contains { $0 != 0 } && zip(zip(bytes(address), remote), mask).allSatisfy { ($0.0 ^ $0.1) & $1 == 0 }
        }
    }

    private static func lanAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        var addresses: [(String, Int)] = []
        for item in sequence(first: list, next: { $0.pointee.ifa_next }) {
            let info = item.pointee
            guard info.ifa_flags & UInt32(IFF_UP) != 0,
                  info.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = info.ifa_addr, address.pointee.sa_family == AF_INET || address.pointee.sa_family == AF_INET6 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard isLAN(.hostPort(host: NWEndpoint.Host(value), port: .any)) else { continue }
            let score = address.pointee.sa_family == AF_INET ? (value.hasPrefix("169.254.") ? 2 : 0) : (value.hasPrefix("fe80:") ? 3 : 1)
            addresses.append((value, score))
        }
        var seen = Set<String>()
        return addresses.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }
            .map(\.0).filter { seen.insert($0).inserted }
    }
}
