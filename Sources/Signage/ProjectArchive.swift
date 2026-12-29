import Foundation
import UniformTypeIdentifiers

enum ProjectArchive {
    static let manifest = "Project.json"
    static let mediaDirectory = "Media"
    static let projectExtension = "mosaiq"
    static let projectTypeIdentifier = "net.harvector.mosaiq.project"
    static let projectType = UTType(exportedAs: projectTypeIdentifier, conformingTo: .zip)
    static let legacyType = UTType(exportedAs: "jp.signage.project", conformingTo: .package)

    static func isArchive(_ url: URL) -> Bool {
        hasExtension(url, "zip") || hasExtension(url, projectExtension)
    }

    static func canOpen(_ url: URL) -> Bool {
        isArchive(url) || hasExtension(url, "signageproj")
    }

    private static func hasExtension(_ url: URL, _ pathExtension: String) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == pathExtension
    }

    static func write(contents: URL, to destination: URL) async throws {
        try Task.checkCancellation()
        let process = tool("zip", ["-q", "-0", "-X", "-r", destination.path, manifest, mediaDirectory])
        process.currentDirectoryURL = contents
        process.standardOutput = FileHandle.nullDevice
        let running = try RunningTool(process)
        try await withTaskCancellationHandler {
            let status = await running.exit.value
            try Task.checkCancellation()
            guard status == 0 else {
                throw SignageError("プロジェクトファイルを作成できませんでした。保存先の空き容量と書き込み権限を確認してください。")
            }
        } onCancel: {
            running.terminate()
        }
    }

    static func readManifest(from archive: URL) async throws -> Data {
        try await read(manifest, from: archive) { input in
            var data = Data()
            while let part = try input.read(upToCount: Storage.transferChunk), !part.isEmpty {
                try Task.checkCancellation()
                guard data.count + part.count <= Document.maxEncodedBytes else {
                    throw SignageError("プロジェクトファイル内のプロジェクト情報がサイズ上限を超えています。")
                }
                data.append(part)
            }
            return data
        }
    }

    static func readAsset<T: Sendable>(_ asset: Asset, from archive: URL,
                                       consume: @escaping @Sendable (FileHandle) throws -> T) async throws -> T {
        try await read("\(mediaDirectory)/\(asset.filename)", from: archive, consume: consume)
    }

    private static func read<T: Sendable>(_ entry: String, from archive: URL,
                                         consume: @escaping @Sendable (FileHandle) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let pipe = Pipe()
        // unzip expands [ ], * and ? in the archive name and could open a neighbouring file. Give it a plain name.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Mosaiq-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("project.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        // Stream one named member. Archive paths and metadata never determine an output path.
        let process = tool("unzip", ["-p", link.path, entry])
        process.standardOutput = pipe.fileHandleForWriting
        let running = try RunningTool(process)
        try? pipe.fileHandleForWriting.close()

        let worker = Task.detached(priority: .utility) {
            defer { try? pipe.fileHandleForReading.close() }
            return try consume(pipe.fileHandleForReading)
        }
        return try await withTaskCancellationHandler {
            let result: T
            do {
                result = try await worker.value
            } catch {
                running.terminate()
                _ = await running.exit.value
                throw error
            }
            let status = await running.exit.value
            try Task.checkCancellation()
            guard status == 0 else {
                throw SignageError("プロジェクトファイル内のファイルを読み込めませんでした。\(entry)")
            }
            return result
        } onCancel: {
            worker.cancel()
            running.terminate()
        }
    }

    private struct RunningTool {
        let process: Process
        let exit: Task<Int32, Never>

        init(_ process: Process) throws {
            let (statuses, finish) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
            process.terminationHandler = { task in
                finish.yield(task.terminationStatus)
                finish.finish()
            }
            try process.run()
            self.process = process
            exit = Task.detached {
                var iterator = statuses.makeAsyncIterator()
                return await iterator.next() ?? -1
            }
        }

        func terminate() {
            if process.isRunning { process.terminate() }
        }
    }

    private static func tool(_ name: String, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/\(name)")
        process.arguments = arguments
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }
}
