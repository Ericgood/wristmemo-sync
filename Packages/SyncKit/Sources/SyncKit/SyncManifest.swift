import Foundation

/// 清单里的一个文件。
public struct SyncFile: Codable, Equatable, Hashable, Sendable {
    public let path: String
    public let sha256: String
    public let size: Int

    public init(path: String, sha256: String, size: Int) {
        self.path = path
        self.sha256 = sha256
        self.size = size
    }
}

/// 手机上次同步时的转写队列和最新录音段开始时间（带时区的 ISO 8601）。
/// 缺少整个快照表示旧版手机没有上报。已上报但没有时间表示录音库为空。
public struct PhoneStatus: Codable, Equatable, Sendable {
    public let pendingCount: Int
    public let latestRecordingAt: String?

    public init(pendingCount: Int, latestRecordingAt: String?) {
        self.pendingCount = pendingCount
        self.latestRecordingAt = latestRecordingAt
    }
}

/// 手机上「应该出现在 Mac 文件夹里」的全部文件。按路径排序，指纹只和内容有关。
public struct SyncManifest: Equatable, Sendable {
    public static let maxFileSize = 64 * 1024 * 1024
    public static let maxFileCount = 100_000

    public let files: [SyncFile]
    public let phoneStatus: PhoneStatus?

    public init(files: [SyncFile], phoneStatus: PhoneStatus? = nil) {
        self.phoneStatus = phoneStatus
        self.files = files.sorted { $0.path < $1.path }
    }

    public static let empty = SyncManifest(files: [])

    /// 文件指纹保持兼容，手机状态单独比较。
    public var head: String {
        let lines = files.map { "\($0.path)\t\($0.sha256)\t\($0.size)\n" }.joined()
        return SyncCrypto.sha256Hex(Data(lines.utf8))
    }

    public var byPath: [String: SyncFile] {
        Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public var totalSize: Int { files.reduce(0) { $0 + $1.size } }

    /// 对方发来的清单先过一遍：路径合法、不重复、大小和哈希的形状正确。
    public func validate() throws {
        if let status = phoneStatus {
            guard status.pendingCount >= 0 else { throw SyncError.invalidManifest }
            if let time = status.latestRecordingAt {
                guard time.utf8.count <= 32, ISO8601DateFormatter().date(from: time) != nil else { throw SyncError.invalidManifest }
            } else if status.pendingCount > 0 {
                throw SyncError.invalidManifest
            }
        }
        guard files.count <= Self.maxFileCount else { throw SyncError.invalidManifest }
        var seen = Set<String>()
        for file in files {
            guard SyncPath.isAllowed(file.path) else { throw SyncError.invalidPath }
            guard seen.insert(file.path.lowercased()).inserted,
                  file.sha256.count == 64, file.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                  (0...Self.maxFileSize).contains(file.size)
            else { throw SyncError.invalidManifest }
        }
    }
}

/// 手机能往 Mac 文件夹里写的路径白名单。Mac 端收到任何路径都先过这里，挡住 `..`、绝对路径和别的目录。
public enum SyncPath {
    /// 手机负责的顶层目录；其余（notes、archive、conflicts、说明文件）都归 Mac 端或用户自己。
    public static let phoneOwnedRoots: Set<String> = ["days", "talk", "chat"]
    static let allowedExtensions: Set<String> = ["md", "json"]

    public static func isAllowed(_ path: String) -> Bool {
        guard path.utf8.count <= 200, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (2...6).contains(components.count), let root = components.first, phoneOwnedRoots.contains(root) else { return false }
        for component in components {
            guard !component.isEmpty, !component.hasPrefix("."),
                  component.unicodeScalars.allSatisfy({ isSafe($0) })
            else { return false }
        }
        guard let name = components.last, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return allowedExtensions.contains(String(name[name.index(after: dot)...]))
    }

    private static func isSafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".": true
        default: false
        }
    }

    /// 某一天两个文件的相对路径，例如 `days/2026/11/2026-11-09.md`。`date` 是 `yyyy-MM-dd`。
    public static func day(_ date: String, extension ext: String) -> String {
        let parts = date.split(separator: "-")
        guard parts.count == 3 else { return "days/\(date).\(ext)" }
        return "days/\(parts[0])/\(parts[1])/\(date).\(ext)"
    }
}
