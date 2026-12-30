import Foundation

/// 这份记录来自哪台手机，写进 manifest.json。
public struct LibrarySource: Codable, Equatable, Sendable {
    public let deviceName: String
    public let deviceID: String

    public init(deviceName: String, deviceID: String) {
        self.deviceName = deviceName
        self.deviceID = deviceID
    }
}

public struct LibraryCommitSummary: Equatable, Sendable {
    public var written: [String] = []
    public var archived: [String] = []
    public var conflicts: [String] = []
}

/// manifest.json 的内容：当前有效文件的清单。每次同步最后才写它，所以它存在就说明那一批文件是完整的。
struct LibraryManifestFile: Codable {
    var schema = 1
    var owner = "wristmemo"
    var head: String
    var updatedAt: String
    var source: LibrarySource
    var files: [SyncFile]
    var phoneStatus: PhoneStatus?
    var phoneStatusAt: String?
    /// 程序自己生成的说明文件（README.md 等）上次写入时的哈希，用来认出用户自己放在那里的同名文件
    var generated: [String: String]?
}

/// Mac 上的记录文件夹。负责三件事：告诉手机缺哪些文件、暂存收到的文件、全部到齐后一次性换上。
/// 规矩：`notes/` 从不触碰；手机上没了的文件移进 `archive/`；用户手改过的生成文件先备份到 `conflicts/`。
public final class LibraryStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var manifestURL: URL { root.appendingPathComponent("manifest.json") }
    /// 程序内部用的目录（暂存区、搜索索引），可以随时删掉重建。
    public var internalDirectory: URL { root.appendingPathComponent(".wristmemo", isDirectory: true) }
    var stagingDirectory: URL { internalDirectory.appendingPathComponent("staging", isDirectory: true) }

    /// 建好目录结构。文件夹只给本人访问。
    public func prepare() throws {
        for directory in [root, internalDirectory, stagingDirectory, root.appendingPathComponent("notes", isDirectory: true)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    /// 上一次完整落盘的清单。没有或读不懂时当作空的：之后收到的文件会和磁盘上已有的逐个比对，不会直接覆盖。
    public func currentManifest() -> SyncManifest {
        guard let file = manifestFile() else { return .empty }
        return SyncManifest(files: file.files.filter { SyncPath.isAllowed($0.path) }, phoneStatus: file.phoneStatus)
    }

    public func manifestInfo() -> (head: String, updatedAt: String, source: LibrarySource, fileCount: Int, phoneStatus: PhoneStatus?, phoneStatusAt: String?)? {
        manifestFile().map { ($0.head, $0.updatedAt, $0.source, $0.files.count, $0.phoneStatus, $0.phoneStatusAt) }
    }

    private func manifestFile() -> LibraryManifestFile? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(LibraryManifestFile.self, from: data)
    }

    /// 文件夹里有没有不是本程序放进去的东西（用来在选文件夹时提醒用户）。
    public func hasForeignContent() -> Bool {
        guard manifestFile() == nil else { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return entries.contains { $0 != ".DS_Store" && $0 != ".wristmemo" && $0 != "notes" }
    }

    /// 新清单里哪些文件这边还没有：既不在当前清单里（或磁盘上被删了），也没有暂存过。
    public func missing(from manifest: SyncManifest) -> [String] {
        let current = currentManifest().byPath
        return manifest.files.compactMap { file in
            if current[file.path]?.sha256 == file.sha256, FileManager.default.fileExists(atPath: url(for: file.path).path) {
                return nil
            }
            return FileManager.default.fileExists(atPath: stagedURL(sha256: file.sha256).path) ? nil : file.path
        }
    }

    public func url(for path: String) -> URL {
        path.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    func stagedURL(sha256: String) -> URL {
        stagingDirectory.appendingPathComponent(sha256)
    }

    public func stagingWriter(for file: SyncFile) throws -> StagingWriter {
        try prepare()
        return try StagingWriter(file: file, partURL: stagingDirectory.appendingPathComponent(file.sha256 + ".part"),
                                 finalURL: stagedURL(sha256: file.sha256))
    }

    // MARK: - 落盘

    /// 把暂存的文件换上去，并让文件夹和新清单完全一致。manifest.json 最后写，作为这一批已完整的标记。
    @discardableResult
    public func commit(_ manifest: SyncManifest, source: LibrarySource, now: Date = Date()) throws -> LibraryCommitSummary {
        try manifest.validate()
        try prepare()
        let fileManager = FileManager.default
        let current = currentManifest().byPath
        let stamp = Self.stamp(now)
        var summary = LibraryCommitSummary()

        // 先确认要换上的文件都在手边，缺一个就整批不动
        var pending: [(file: SyncFile, staged: URL)] = []
        for file in manifest.files {
            let destination = url(for: file.path)
            let existsOnDisk = fileManager.fileExists(atPath: destination.path)
            if current[file.path]?.sha256 == file.sha256, existsOnDisk { continue }
            let staged = stagedURL(sha256: file.sha256)
            if fileManager.fileExists(atPath: staged.path) {
                pending.append((file, staged))
            } else if existsOnDisk, (try? Self.sha256(of: destination)) == file.sha256 {
                continue
            } else {
                throw SyncError.missingFile
            }
        }

        for (file, staged) in pending {
            let destination = url(for: file.path)
            try ensureNoSymlinks(upTo: destination)
            if fileManager.fileExists(atPath: destination.path) {
                let onDisk = try Self.sha256(of: destination)
                if onDisk == file.sha256 { continue }
                // 磁盘上的内容不是我们上次写的那份：用户改过，或者是不认识的文件。先留一份再换
                if current[file.path]?.sha256 != onDisk {
                    try preserve(destination, path: file.path, under: "conflicts", stamp: stamp)
                    summary.conflicts.append(file.path)
                }
            }
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            try Data(contentsOf: staged).write(to: destination, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            summary.written.append(file.path)
        }

        // 手机上已经没有的文件不直接删，移进 archive
        let wanted = Set(manifest.files.map(\.path))
        for path in current.keys.sorted() where !wanted.contains(path) {
            let existing = url(for: path)
            guard fileManager.fileExists(atPath: existing.path) else { continue }
            try ensureNoSymlinks(upTo: existing)
            try preserve(existing, path: path, under: "archive", stamp: stamp, move: true)
            summary.archived.append(path)
        }

        let previous = manifestFile()
        // 只更新手机快照时，保留文字内容的落盘时间，不改写索引和用户的说明文件。
        if var file = previous, file.source == source, file.files == manifest.files, pending.isEmpty {
            file.phoneStatus = manifest.phoneStatus
            file.phoneStatusAt = manifest.phoneStatus == nil ? nil : Self.iso(now)
            try saveManifest(file)
            return summary
        }
        let recorded = previous?.generated ?? [:]
        var generated: [String: String] = [:]
        for (name, text) in [
            ("README.md", LibraryDocs.readme), ("AGENTS.md", LibraryDocs.agents),
            ("index.md", LibraryDocs.index(for: manifest, source: source, updatedAt: Self.iso(now))),
        ] {
            generated[name] = try writeGenerated(text, to: name, recorded: recorded[name], stamp: stamp, summary: &summary)
        }

        let file = LibraryManifestFile(head: manifest.head, updatedAt: Self.iso(now), source: source, files: manifest.files,
                                       phoneStatus: manifest.phoneStatus, phoneStatusAt: manifest.phoneStatus == nil ? nil : Self.iso(now),
                                       generated: generated)
        try saveManifest(file)
        try? fileManager.removeItem(at: stagingDirectory)
        return summary
    }

    private func saveManifest(_ file: LibraryManifestFile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: manifestURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
    }

    /// 把一个文件留存到 conflicts/ 或 archive/ 下：`<目录>/<时间>/<原路径>`。
    private func preserve(_ url: URL, path: String, under directory: String, stamp: String, move: Bool = false) throws {
        let base = root.appendingPathComponent(directory, isDirectory: true).appendingPathComponent(stamp, isDirectory: true)
        var target = path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path) {
            attempt += 1
            target = target.deletingLastPathComponent()
                .appendingPathComponent("\(attempt)-" + url.lastPathComponent)
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if move {
            try FileManager.default.moveItem(at: url, to: target)
        } else {
            try FileManager.default.copyItem(at: url, to: target)
        }
    }

    /// 写程序自己的说明文件，返回写入内容的哈希。内容没变就不重写。
    /// 那个位置上如果是别人放的同名文件（或者用户改过），先备份到 conflicts/ 再替换。
    private func writeGenerated(
        _ text: String, to name: String, recorded: String?, stamp: String, summary: inout LibraryCommitSummary
    ) throws -> String {
        let url = root.appendingPathComponent(name)
        let data = Data(text.utf8)
        let hash = SyncCrypto.sha256Hex(data)
        if let existing = try? Data(contentsOf: url) {
            if existing == data { return hash }
            if SyncCrypto.sha256Hex(existing) != recorded {
                try ensureNoSymlinks(upTo: url)
                try preserve(url, path: name, under: "conflicts", stamp: stamp)
                summary.conflicts.append(name)
            }
        }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return hash
    }

    /// 目标路径上（文件夹根目录以内）不能有符号链接，否则可能被引到文件夹外面去写。
    private func ensureNoSymlinks(upTo destination: URL) throws {
        var current = destination
        let rootPath = root.standardizedFileURL.path
        while current.standardizedFileURL.path.count > rootPath.count {
            if let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                throw SyncError.libraryUnavailable
            }
            current = current.deletingLastPathComponent()
        }
    }

    static func sha256(of url: URL) throws -> String {
        SyncCrypto.sha256Hex(try Data(contentsOf: url))
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}

/// 一个正在接收的文件：边收边写、边算哈希，收完校验通过才算数。
public final class StagingWriter {
    private let file: SyncFile
    private let partURL: URL
    private let finalURL: URL
    private let handle: FileHandle
    private var hasher = StreamingSHA256()
    private var received = 0

    init(file: SyncFile, partURL: URL, finalURL: URL) throws {
        self.file = file
        self.partURL = partURL
        self.finalURL = finalURL
        try? FileManager.default.removeItem(at: partURL)
        guard FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SyncError.libraryUnavailable
        }
        handle = try FileHandle(forWritingTo: partURL)
    }

    public var remaining: Int { file.size - received }

    public func append(_ data: Data) throws {
        guard data.count <= remaining else {
            abort()
            throw SyncError.sizeMismatch
        }
        try handle.write(contentsOf: data)
        hasher.update(data)
        received += data.count
    }

    /// 大小和哈希都对上才转正，否则丢弃。
    public func finish() throws {
        try handle.close()
        guard received == file.size else {
            try? FileManager.default.removeItem(at: partURL)
            throw SyncError.sizeMismatch
        }
        guard hasher.finalizeHex() == file.sha256 else {
            try? FileManager.default.removeItem(at: partURL)
            throw SyncError.hashMismatch
        }
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: partURL, to: finalURL)
    }

    public func abort() {
        try? handle.close()
        try? FileManager.default.removeItem(at: partURL)
    }
}
