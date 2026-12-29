import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor Storage {
    static let transferChunk = 256 * 1024
    nonisolated let root: URL
    nonisolated let media: URL
    private let projects: URL
    private let staging: URL
    private var lastSaved: [UUID: Int64] = [:]
    private var removedProjects = Set<UUID>()
    private var incoming: [UUID: Incoming] = [:]

    private struct Incoming {
        let asset: Asset
        let url: URL
        let file: FileHandle
        var hash = SHA256()
        var count: Int64 = 0
    }

    init(root: URL) {
        self.root = root
        media = root.appendingPathComponent("Media", isDirectory: true)
        projects = root.appendingPathComponent("Projects", isDirectory: true)
        staging = root.appendingPathComponent("Transfers", isDirectory: true)
    }

    nonisolated static var appRoot: URL {
        if let path = ProcessInfo.processInfo.environment["SIGNAGE_DATA_DIRECTORY"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Signage", isDirectory: true)
    }

    nonisolated func url(for asset: Asset) -> URL? {
        guard asset.isValid else { return nil }
        return media.appendingPathComponent(asset.filename)
    }

    nonisolated func contains(_ asset: Asset) -> Bool {
        guard let url = url(for: asset),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return false }
        return info.isRegularFile == true && info.isSymbolicLink != true && info.fileSize.map(Int64.init) == asset.bytes
    }

    func open() throws -> ([Document], Int) {
        try prepare()
        for file in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            try? FileManager.default.removeItem(at: file)
        }
        let urls = try FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var rejected = 0
        var library: [Document] = []
        for url in urls {
            guard let document = try? Self.decode(url), document.id.uuidString == url.deletingPathExtension().lastPathComponent else {
                rejected += 1
                continue
            }
            library.append(document)
            lastSaved[document.id] = document.revision
        }
        return (library.sorted { $0.draft.name.localizedStandardCompare($1.draft.name) == .orderedAscending }, rejected)
    }

    func save(_ document: Document) throws {
        guard !removedProjects.contains(document.id), lastSaved[document.id].map({ $0 <= document.revision }) ?? true else { return }
        let data = try Self.encode(document)
        try prepare()
        try data.write(to: projects.appendingPathComponent("\(document.id.uuidString).json"), options: .atomic)
        lastSaved[document.id] = document.revision
    }

    func removeProject(_ document: Document) throws {
        guard !removedProjects.contains(document.id) else { return }
        let archive = root.appendingPathComponent("Deleted Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try save(document)
        let filename = "\(document.id.uuidString).json"
        try FileManager.default.moveItem(at: projects.appendingPathComponent(filename),
                                         to: archive.appendingPathComponent(filename))
        removedProjects.insert(document.id)
        lastSaved[document.id] = nil
    }

    nonisolated static func encode(_ document: Document) throws -> Data {
        guard document.isValid else { throw SignageError("プロジェクトの設定値が範囲外です。") }
        let data = try JSONEncoder().encode(document)
        guard data.count <= Document.maxEncodedBytes else { throw SignageError("プロジェクトのデータ量が上限を超えています。") }
        return data
    }

    private nonisolated static func decode(_ url: URL) throws -> Document {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= Document.maxEncodedBytes else {
            throw SignageError("プロジェクトファイルが無効です。")
        }
        return try decode(Data(contentsOf: url))
    }

    private nonisolated static func decode(_ data: Data) throws -> Document {
        guard let document = try? JSONDecoder().decode(Document.self, from: data), document.isValid else {
            throw SignageError("プロジェクト形式または設定値が無効です。")
        }
        return document
    }

    func importMedia(_ source: URL, kind: MediaKind) async throws -> Asset {
        try prepare()
        let ext = source.pathExtension.lowercased()
        let info = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let size = Int64(info.fileSize ?? 0)
        var asset = Asset(id: String(repeating: "0", count: 64), name: source.lastPathComponent,
                          kind: kind, ext: ext, bytes: size)
        guard info.isRegularFile == true, asset.isValid else {
            throw SignageError("形式またはサイズに対応していません。画像は PNG・JPEG（128 MiB まで）、動画は MP4・MOV・M4V（8 GiB まで）です。")
        }
        let temp = staging.appendingPathComponent("\(UUID()).\(ext)")
        defer { try? FileManager.default.removeItem(at: temp) }
        asset.id = try copyAndHash(source, to: temp, expected: size)
        let dimensions = try await Self.inspect(temp, asset: asset)
        asset.width = dimensions?.0
        asset.height = dimensions?.1
        try install(temp, asset)
        return asset
    }

    func export(_ document: Document, to destination: URL) async throws {
        let data = try Self.encode(document)
        try validateAssetSizes(in: document)
        try prepare()
        let fm = FileManager.default
        let working = staging.appendingPathComponent("Export-\(UUID())", isDirectory: true)
        let files = working.appendingPathComponent(ProjectArchive.mediaDirectory, isDirectory: true)
        let zip = destination.deletingLastPathComponent().appendingPathComponent(".Signage-\(UUID()).zip")
        defer {
            try? fm.removeItem(at: zip)
            try? fm.removeItem(at: working)
        }
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try data.write(to: working.appendingPathComponent(ProjectArchive.manifest), options: .atomic)
        for asset in document.assets {
            try Task.checkCancellation()
            guard contains(asset), let source = url(for: asset) else { throw SignageError("素材が見つかりません。\(asset.name)") }
            let target = files.appendingPathComponent(asset.filename)
            do { try fm.linkItem(at: source, to: target) }
            catch { try fm.copyItem(at: source, to: target) }
        }
        try await ProjectArchive.write(contents: working, to: zip)
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: zip)
        } else {
            try fm.moveItem(at: zip, to: destination)
        }
    }

    func importProject(_ url: URL) async throws -> Document {
        try prepare()
        guard ProjectArchive.canOpen(url) else {
            throw SignageError("Mosaïq プロジェクト（.mosaiq）、ZIP、または従来の .signageproj ファイルを選んでください。")
        }
        let isArchive = ProjectArchive.isArchive(url)
        if isArchive {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw SignageError("プロジェクトファイルが無効です。") }
        }
        var document = if isArchive {
            try Self.decode(await ProjectArchive.readManifest(from: url))
        } else {
            try Self.decode(url.appendingPathComponent(ProjectArchive.manifest))
        }
        try validateAssetSizes(in: document)

        let externalMedia = url.appendingPathComponent(ProjectArchive.mediaDirectory, isDirectory: true)
        if !isArchive && !document.assets.isEmpty {
            let directory = try externalMedia.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard directory.isDirectory == true, directory.isSymbolicLink != true else {
                throw SignageError("パッケージの素材フォルダが無効です。")
            }
        }

        let working = staging.appendingPathComponent("Import-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: working) }
        try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
        var verified: [(URL, Asset)] = []
        for asset in document.assets where isArchive || !contains(asset) {
            try Task.checkCancellation()
            let temp = working.appendingPathComponent(asset.filename)
            let hash: String
            if isArchive {
                hash = try await ProjectArchive.readAsset(asset, from: url) {
                    try Self.copyAndHash($0, to: temp, expected: asset.bytes)
                }
            } else {
                let source = externalMedia.appendingPathComponent(asset.filename)
                let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw SignageError("素材ファイルが無効です。") }
                hash = try copyAndHash(source, to: temp, expected: asset.bytes)
            }
            guard hash == asset.id else { throw SignageError("素材の完全性を確認できませんでした。\(asset.name)") }
            _ = try await Self.inspect(temp, asset: asset)
            verified.append((temp, asset))
        }
        try Task.checkCancellation()
        for (temp, asset) in verified { try install(temp, asset) }
        document.id = UUID()
        try save(document)
        return document
    }

    private func validateAssetSizes(in document: Document) throws {
        var sizes: [String: Int64] = [:]
        for asset in document.draft.assets + document.published.assets {
            if let previous = sizes.updateValue(asset.bytes, forKey: asset.filename), previous != asset.bytes {
                throw SignageError("プロジェクトに矛盾する素材情報があります。\(asset.name)")
            }
        }
    }

    func begin(_ asset: Asset) throws -> UUID {
        guard asset.isValid else { throw SignageError("素材の情報が無効です。") }
        try prepare()
        let id = UUID()
        let temp = staging.appendingPathComponent("\(id.uuidString).\(asset.ext)")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw SignageError("素材の一時ファイルを作成できません。")
        }
        incoming[id] = try Incoming(asset: asset, url: temp, file: FileHandle(forWritingTo: temp))
        return id
    }

    func append(_ data: Data, to id: UUID) throws {
        guard var transfer = incoming[id], !data.isEmpty, data.count <= Self.transferChunk,
              transfer.count + Int64(data.count) <= transfer.asset.bytes else {
            throw SignageError("素材転送のサイズが無効です。")
        }
        try transfer.file.write(contentsOf: data)
        transfer.hash.update(data: data)
        transfer.count += Int64(data.count)
        incoming[id] = transfer
    }

    func finish(_ id: UUID) async throws {
        guard let transfer = incoming.removeValue(forKey: id) else { throw SignageError("素材転送が見つかりません。") }
        defer { try? FileManager.default.removeItem(at: transfer.url) }
        try transfer.file.close()
        guard transfer.count == transfer.asset.bytes, Self.hex(transfer.hash.finalize()) == transfer.asset.id else {
            throw SignageError("素材の完全性を確認できませんでした。")
        }
        _ = try await Self.inspect(transfer.url, asset: transfer.asset)
        try install(transfer.url, transfer.asset)
    }

    func cancel(_ id: UUID) {
        guard let transfer = incoming.removeValue(forKey: id) else { return }
        try? transfer.file.close()
        try? FileManager.default.removeItem(at: transfer.url)
    }

    private func prepare() throws {
        for directory in [projects, media, staging] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func install(_ temp: URL, _ asset: Asset) throws {
        guard let target = url(for: asset) else { throw SignageError("無効な素材です。") }
        guard !contains(asset) else { return }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: target)
        }
    }

    private func copyAndHash(_ source: URL, to target: URL, expected: Int64) throws -> String {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        return try Self.copyAndHash(input, to: target, expected: expected)
    }

    private nonisolated static func copyAndHash(_ input: FileHandle, to target: URL, expected: Int64) throws -> String {
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw SignageError("素材の一時ファイルを作成できません。")
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = SHA256()
        var copied: Int64 = 0
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            copied += Int64(data.count)
            guard copied <= expected else { throw SignageError("読み込み中に素材が変更されました。") }
            hash.update(data: data)
            try output.write(contentsOf: data)
        }
        guard copied == expected else { throw SignageError("素材のサイズが一致しません。") }
        return Self.hex(hash.finalize())
    }

    private nonisolated static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    private nonisolated static func inspect(_ url: URL, asset: Asset) async throws -> (Int, Int)? {
        if asset.kind == .image {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let type = CGImageSourceGetType(source) as String?,
                  type == (asset.ext == "png" ? UTType.png.identifier : UTType.jpeg.identifier),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...32768).contains(width), (1...32768).contains(height),
                  CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 16
                  ] as CFDictionary) != nil else {
                throw SignageError("画像を読み込めません。\(asset.name)")
            }
            let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            return (5...8).contains(orientation) ? (height, width) : (width, height)
        }
        let video = AVURLAsset(url: url)
        guard try await video.load(.isPlayable), !(try await video.loadTracks(withMediaType: .video)).isEmpty else {
            throw SignageError("AVFoundation で動画を再生できません。\(asset.name)")
        }
        return nil
    }
}
