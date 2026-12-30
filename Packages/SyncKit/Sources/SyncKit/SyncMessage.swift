import Foundation

/// 手机和 Mac 之间的 JSON 消息。字段都是可选的，每种 op 只用其中几个。
public struct SyncMessage: Codable, Equatable, Sendable {
    public enum Op: String, Codable, Sendable {
        /// Mac → 手机：连接一建立就发，带随机数
        case challenge
        /// 手机 → Mac：已配对设备报到
        case hello
        /// Mac → 手机：报到通过，带 Mac 上已有的清单指纹
        case welcome
        /// 手机 → Mac：首次配对，带手机生成的长期密钥
        case pair
        /// Mac → 手机：配对成功
        case paired
        /// 手机 → Mac：完整的文件清单
        case manifest
        /// Mac → 手机：缺哪些文件
        case need
        /// 手机 → Mac：接下来的正文帧属于哪个文件
        case put
        /// 手机 → Mac：文件都发完了，请落盘
        case commit
        /// Mac → 手机：已完整落盘
        case committed
        case error
        case bye
    }

    public static let protocolVersion = 1

    public var op: Op
    public var proto: Int?
    public var nonce: Data?
    public var pairID: String?
    public var proof: Data?
    public var deviceName: String?
    public var deviceID: String?
    public var newKey: Data?
    public var head: String?
    public var hosts: [String]?
    public var port: Int?
    public var files: [SyncFile]?
    public var phoneStatus: PhoneStatus?
    public var paths: [String]?
    public var path: String?
    public var sha256: String?
    public var size: Int?
    public var error: String?

    public init(_ op: Op) {
        self.op = op
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SyncMessage {
        try JSONDecoder().decode(SyncMessage.self, from: data)
    }
}

/// 同步过程中的失败。`code` 会原样发给对方并写进日志，所以只放不含隐私的短标识。
public struct SyncError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: String

    public init(_ code: String) {
        self.code = code
    }

    public var description: String { code }

    public static let unexpectedMessage = SyncError("unexpected_message")
    public static let unsupportedProtocol = SyncError("unsupported_protocol")
    public static let unknownPair = SyncError("unknown_pair")
    public static let badProof = SyncError("bad_proof")
    public static let pairingClosed = SyncError("pairing_closed")
    public static let invalidPath = SyncError("invalid_path")
    public static let invalidManifest = SyncError("invalid_manifest")
    public static let hashMismatch = SyncError("hash_mismatch")
    public static let sizeMismatch = SyncError("size_mismatch")
    public static let tooLarge = SyncError("too_large")
    public static let missingFile = SyncError("missing_file")
    public static let headMismatch = SyncError("head_mismatch")
    public static let connectionClosed = SyncError("connection_closed")
    public static let timeout = SyncError("timeout")
    public static let unreachable = SyncError("unreachable")
    /// 用户在手机上没有确认这次配对
    public static let declined = SyncError("declined")
    public static let libraryUnavailable = SyncError("library_unavailable")
}
