import Foundation
import SyncKit

public enum WristMemoVersion {
    public static let current = "0.2.0"
}

/// Mac 端自己的文件都放在一个目录里（默认 `~/Library/Application Support/WristMemo`）。
/// 记录文件夹是另一个位置，由用户指定。
public struct AppPaths: Sendable {
    public static let defaultPort = 47_321
    public static let defaultLabel = "io.github.ericgood.wristmemo.sync"

    public let home: URL

    public init(home: URL) {
        self.home = home
    }

    /// 环境变量 `WRISTMEMO_HOME` 可以改位置，测试和演练用。
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        if let custom = environment["WRISTMEMO_HOME"], !custom.isEmpty {
            return AppPaths(home: URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return AppPaths(home: support.appendingPathComponent("WristMemo", isDirectory: true))
    }

    public var config: URL { home.appendingPathComponent("config.json") }
    public var pairs: URL { home.appendingPathComponent("pairs.json") }
    public var pending: URL { home.appendingPathComponent("pending.json") }
    public var state: URL { home.appendingPathComponent("state.json") }
    public var logs: URL { home.appendingPathComponent("logs", isDirectory: true) }
    public var serveLog: URL { logs.appendingPathComponent("serve.log") }
    public var binary: URL { home.appendingPathComponent("bin/wristmemo") }

    public func prepare() throws {
        for directory in [home, logs] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

/// 读写只有本人可读的小 JSON 文件。
enum JSONFile {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public struct Config: Codable, Equatable, Sendable {
    /// 记录文件夹（绝对路径）
    public var libraryPath: String
    public var port: Int
    /// 这台 Mac 的编号，首次设置时随机生成
    public var macID: String

    public init(libraryPath: String, port: Int = AppPaths.defaultPort, macID: String = SyncCrypto.hex(SyncCrypto.randomBytes(8))) {
        self.libraryPath = libraryPath
        self.port = port
        self.macID = macID
    }

    public static func load(_ paths: AppPaths) -> Config? {
        JSONFile.read(Config.self, from: paths.config)
    }

    public func save(_ paths: AppPaths) throws {
        try JSONFile.write(self, to: paths.config)
    }
}

/// 一台已配对的手机。密钥存在只有本人可读的文件里：能读到它的本机程序本来就能直接读记录文件夹。
public struct PairRecord: Codable, Equatable, Sendable {
    public var pairID: String
    public var key: Data
    public var deviceName: String
    public var deviceID: String
    public var pairedAt: Date
    /// 这台手机的记录放在哪个文件夹
    public var libraryPath: String
}

public struct PairStore: Codable, Equatable, Sendable {
    public var pairs: [PairRecord] = []

    public init(pairs: [PairRecord] = []) {
        self.pairs = pairs
    }

    public static func load(_ paths: AppPaths) -> PairStore {
        JSONFile.read(PairStore.self, from: paths.pairs) ?? PairStore()
    }

    public func save(_ paths: AppPaths) throws {
        try JSONFile.write(self, to: paths.pairs)
    }

    public func record(pairID: String) -> PairRecord? {
        pairs.first { $0.pairID == pairID }
    }

    /// 新配对的手机用哪个文件夹：同一台手机重新配对沿用原来的；第一台用设置的文件夹；再多的各用各的。
    public func libraryPath(forDeviceID deviceID: String, pairID: String, defaultPath: String) -> String {
        if !deviceID.isEmpty, let existing = pairs.first(where: { $0.deviceID == deviceID }) { return existing.libraryPath }
        if !pairs.contains(where: { $0.libraryPath == defaultPath }) { return defaultPath }
        return defaultPath + "-" + String(pairID.prefix(6))
    }

    /// 加入新配对；同一台手机以前的配对作废。
    public mutating func add(_ record: PairRecord) {
        pairs.removeAll { $0.pairID == record.pairID || (!record.deviceID.isEmpty && $0.deviceID == record.deviceID) }
        pairs.append(record)
    }
}

/// 正在等待扫码的配对：`wristmemo pair` 写入，后台服务读取。短期有效，配对成功或过期就删掉。
public struct PendingPairing: Codable, Equatable, Sendable {
    public static let lifetime: TimeInterval = 300

    /// 配对网页地址里的随机令牌
    public var token: String
    public var expiresAt: Date
    public var qrOffer: PairingOffer
    public var manualOffer: PairingOffer?
    public var manualCode: String?

    public var offers: [PairingOffer] { [qrOffer] + (manualOffer.map { [$0] } ?? []) }

    public func isValid(now: Date = Date()) -> Bool { now < expiresAt }

    public static func make(macID: String, hosts: [String], ipv4: [UInt8]?, port: Int, now: Date = Date()) -> PendingPairing {
        let secret = SyncCrypto.randomBytes(10)
        let code = ipv4.flatMap { PairingOffer.manualCode(ipv4: $0, port: port, secret: secret) }
        let manual = code.flatMap { _ in
            ipv4.map { PairingOffer.manualOffer(secret: secret, hosts: [$0.map(String.init).joined(separator: ".")], port: port, macID: macID) }
        }
        return PendingPairing(
            token: SyncCrypto.hex(SyncCrypto.randomBytes(16)),
            expiresAt: now.addingTimeInterval(lifetime),
            qrOffer: PairingOffer.make(macID: macID, hosts: hosts, port: port),
            manualOffer: manual, manualCode: code
        )
    }

    /// 这次配对的公开标识：令牌的哈希前 12 位。
    public var id: String { String(SyncCrypto.sha256Hex(Data(token.utf8)).prefix(12)) }

    public static func load(_ paths: AppPaths) -> PendingPairing? {
        JSONFile.read(PendingPairing.self, from: paths.pending)
    }

    public func save(_ paths: AppPaths) throws {
        try JSONFile.write(self, to: paths.pending)
    }

    public static func clear(_ paths: AppPaths) {
        try? FileManager.default.removeItem(at: paths.pending)
    }
}

/// 后台服务对外公开的状态（不含密钥和记录内容），`wristmemo status` 读它。
public struct DaemonState: Codable, Equatable, Sendable {
    public struct PairState: Codable, Equatable, Sendable {
        public var lastSyncAt: Date?
        public var lastAttemptAt: Date?
        public var lastError: String?
        public var lastReceivedFiles: Int?
    }

    public struct Pairing: Codable, Equatable, Sendable {
        /// waiting（等扫码）、paired（已配对，正在传）、done（首次同步完成）、sync_failed（已配对但首次同步没完成）、expired
        public var state: String
        public var deviceName: String?
        public var receivedFiles: Int = 0
        public var totalFiles: Int = 0
        public var pagePort: Int?
        public var expiresAt: Date?
        /// 这次配对的标识（由页面令牌算出的摘要，本身不能用来打开页面），命令行靠它确认状态属于自己发起的那次配对
        public var id: String?
    }

    public var version = WristMemoVersion.current
    public var pid: Int32 = 0
    /// 后台服务的可执行文件路径，用来确认状态文件里的进程号还是它本人
    public var executable: String?
    public var startedAt = Date()
    public var port = 0
    public var listening = false
    public var listenError: String?
    public var pairs: [String: PairState] = [:]
    public var pairing: Pairing?

    public init() {}

    public static func load(_ paths: AppPaths) -> DaemonState? {
        JSONFile.read(DaemonState.self, from: paths.state)
    }

    public func save(_ paths: AppPaths) {
        try? JSONFile.write(self, to: paths.state)
    }

    /// 状态文件里的进程是否还活着，并且确实是后台服务本人。
    /// 服务退出后进程号可能被别的程序占用，只看进程号会误报，还可能把信号发给不相干的进程。
    public var isAlive: Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        guard let executable else { return true }
        return Self.executablePath(of: pid) == executable
    }

    public static func executablePath(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
