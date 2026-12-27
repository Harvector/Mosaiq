import Foundation
import Network

struct ProjectItem: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
}

struct HostSnapshot: Codable, Equatable {
    var sequence: UInt64
    var document: Document?
    var playback: PlaybackStatus
    var displays: [DisplayInfo]
    var selectedDisplay: String?
    var projects: [ProjectItem]

    var isValid: Bool {
        document?.isValid != false && displays.count <= 32 && projects.count <= 1024 &&
        displays.allSatisfy { $0.id.utf8.count <= 128 && $0.name.utf8.count <= 512 } &&
        projects.allSatisfy { $0.name.utf8.count <= 512 }
    }
}

enum Operation: Codable {
    case edit(UUID, Int64, Project)
    case mode(UUID, Int64, EditMode, Document.DraftDecision?)
    case publish(UUID, Int64)
    case display(String?)
    case playback(PlaybackCommand)
    case select(UUID, Int64, UUID)
    case create(UUID?, Int64?, String)
    case remove(UUID, Int64)
}

enum WireMessage: Codable {
    enum Stage: String, Codable { case ready, done, failed }
    case authenticate(UUID, String, String?, String?)
    case session(UUID, String, String?)
    case reject(String)
    case snapshot(HostSnapshot)
    case request(UUID, Operation)
    case answer(UUID, String?)
    case offer(UUID, Asset)
    case assetStatus(UUID, Stage, String?)
    case fetch(UUID, String)
    case data(UUID, Data)
    case end(UUID)
    case cancel(UUID)
}

@MainActor
final class WireLink {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "jp.signage.wire")
    private var receiver: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private(set) var closed = false
    var onReady: (() -> Void)?
    var onMessage: ((WireMessage) async throws -> Void)?
    var onClose: ((String?) -> Void)?
    var onWaiting: ((String) -> Void)?

    static let maxPayload = 3 * 1024 * 1024
    var endpoint: NWEndpoint { connection.endpoint }

    init(_ connection: NWConnection) { self.connection = connection }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.stateChanged(state) }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.close("接続がタイムアウトしました。")
        }
        connection.start(queue: queue)
    }

    func send(_ message: WireMessage) async throws {
        guard !closed else { throw SignageError("接続は終了しました。") }
        let payload = try JSONEncoder().encode(message)
        guard !payload.isEmpty, payload.count <= Self.maxPayload else { throw SignageError("送信データが上限を超えています。") }
        var length = UInt32(payload.count).bigEndian
        let packet = withUnsafeBytes(of: &length) { Data($0) } + payload
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func close(_ message: String? = nil) {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        receiver?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = onClose
        onClose = nil
        onMessage = nil
        onReady = nil
        onWaiting = nil
        callback?(message)
    }

    private func stateChanged(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            timeout?.cancel()
            onReady?()
            guard receiver == nil else { return }
            receiver = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled {
                        let header = try await self.receive(4)
                        let size = header.reduce(0) { ($0 << 8) | Int($1) }
                        guard (1...Self.maxPayload).contains(size) else { throw SignageError("受信データが上限を超えています。") }
                        let payload = try await self.receive(size)
                        let message = try await Task.detached(priority: .utility) {
                            try JSONDecoder().decode(WireMessage.self, from: payload)
                        }.value
                        try Task.checkCancellation()
                        try await self.onMessage?(message)
                    }
                } catch {
                    self.close(error.localizedDescription)
                }
            }
        case .waiting(let error):
            onWaiting?(error.localizedDescription)
        case .failed(let error):
            close(error.localizedDescription)
        case .cancelled:
            close()
        default:
            break
        }
    }

    private func receive(_ size: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == size { continuation.resume(returning: data) }
                else { continuation.resume(throwing: SignageError("接続先が通信を終了しました。")) }
            }
        }
    }
}

func streamAsset(_ asset: Asset, id: UUID, storage: Storage, link: WireLink) async throws {
    guard storage.contains(asset), let url = storage.url(for: asset) else {
        throw SignageError("素材が見つかりません。\(asset.name)")
    }
    let read = Task.detached(priority: .utility) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes: Int64 = 0
        while let part = try file.read(upToCount: Storage.transferChunk), !part.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(part.count)
            guard bytes <= asset.bytes else { throw SignageError("送信中に素材が変更されました。") }
            try await link.send(.data(id, part))
        }
        guard bytes == asset.bytes else { throw SignageError("素材をすべて読み込めませんでした。") }
        try await link.send(.end(id))
    }
    try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
}
