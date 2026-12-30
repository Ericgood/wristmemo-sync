import Foundation

/// Mac 自己的信息：握手时告诉手机，手机存下来供下次连接用。
public struct SyncHostInfo: Equatable, Sendable {
    public let name: String
    public let deviceID: String
    public let hosts: [String]
    public let port: Int

    public init(name: String, deviceID: String, hosts: [String], port: Int) {
        self.name = name
        self.deviceID = deviceID
        self.hosts = hosts
        self.port = port
    }
}

/// 一次同步会话的结果，给日志和状态用（不含任何记录内容）。
public struct SyncSessionReport: Equatable, Sendable {
    public var pairID: String?
    public var deviceName: String?
    public var newlyPaired = false
    public var committed = false
    public var upToDate = false
    public var receivedFiles = 0
    public var receivedBytes = 0
    public var summary: LibraryCommitSummary?
    public var error: String?

    public init() {}
}

/// Mac 端会话要问外面的事：有哪些密钥、配对成功后存哪、记录文件夹在哪。
public protocol SyncServerDelegate: Sendable {
    /// 已配对设备的长期密钥
    func key(forPair pairID: String) async -> Data?
    /// 正在等待扫码的一次性配对信息
    func pendingOffer(forPair pairID: String) async -> PairingOffer?
    /// 配对成功：保存长期密钥，作废一次性配对信息
    func completePairing(offer: PairingOffer, newKey: Data, deviceName: String, deviceID: String) async throws
    func hostInfo() async -> SyncHostInfo
    func library(forPair pairID: String) async throws -> LibraryStore
    func source(forPair pairID: String) async -> LibrarySource
    func progress(pairID: String, receivedFiles: Int, totalFiles: Int) async
}

/// Mac 端处理一条连接的完整流程。
public enum SyncServer {
    @discardableResult
    public static func serve(channel: any SyncChannel, delegate: any SyncServerDelegate) async -> SyncSessionReport {
        var report = SyncSessionReport()
        do {
            try await run(channel: channel, delegate: delegate, report: &report)
        } catch {
            let code = (error as? SyncError)?.code ?? "internal_error"
            report.error = code
            var message = SyncMessage(.error)
            message.error = code
            try? await channel.send(message)
        }
        channel.close()
        return report
    }

    private static func run(channel: any SyncChannel, delegate: any SyncServerDelegate, report: inout SyncSessionReport) async throws {
        let nonce = SyncCrypto.randomBytes(SyncCrypto.nonceLength)
        var challenge = SyncMessage(.challenge)
        challenge.proto = SyncMessage.protocolVersion
        challenge.nonce = nonce
        // 能走到这里的对方已经持有密钥；报上电脑名，手机配对前给用户确认
        let host = await delegate.hostInfo()
        challenge.deviceName = host.name
        try await channel.send(challenge)

        let first = try await channel.receiveMessage()
        guard first.proto == SyncMessage.protocolVersion else { throw SyncError.unsupportedProtocol }
        guard let pairID = first.pairID, let proof = first.proof else { throw SyncError.unexpectedMessage }
        let deviceName = String((first.deviceName ?? "iPhone").prefix(64))
        report.pairID = pairID
        report.deviceName = deviceName

        let replyOp: SyncMessage.Op
        switch first.op {
        case .hello:
            guard let key = await delegate.key(forPair: pairID) else { throw SyncError.unknownPair }
            guard SyncCrypto.isValidProof(proof, key: key, nonce: nonce, pairID: pairID) else { throw SyncError.badProof }
            replyOp = .welcome
        case .pair:
            guard let offer = await delegate.pendingOffer(forPair: pairID) else { throw SyncError.pairingClosed }
            guard SyncCrypto.isValidProof(proof, key: offer.key, nonce: nonce, pairID: pairID) else { throw SyncError.badProof }
            guard let newKey = first.newKey, newKey.count == SyncCrypto.keyLength, newKey != offer.key else {
                throw SyncError.unexpectedMessage
            }
            let deviceID = String((first.deviceID ?? "").prefix(64))
            try await delegate.completePairing(offer: offer, newKey: newKey, deviceName: deviceName, deviceID: deviceID)
            report.newlyPaired = true
            replyOp = .paired
        default:
            throw SyncError.unexpectedMessage
        }

        let library = try await delegate.library(forPair: pairID)
        var reply = SyncMessage(replyOp)
        reply.proto = SyncMessage.protocolVersion
        reply.deviceName = host.name
        reply.deviceID = host.deviceID
        reply.hosts = host.hosts
        reply.port = host.port
        reply.head = library.currentManifest().head
        try await channel.send(reply)

        let next = try await channel.receiveMessage()
        if next.op == .bye {
            report.upToDate = true
            return
        }
        guard next.op == .manifest, let files = next.files else { throw SyncError.unexpectedMessage }
        let manifest = SyncManifest(files: files, phoneStatus: next.phoneStatus)
        try manifest.validate()
        guard next.head == manifest.head else { throw SyncError.headMismatch }

        let missing = library.missing(from: manifest)
        var need = SyncMessage(.need)
        need.paths = missing
        try await channel.send(need)

        let byPath = manifest.byPath
        var outstanding = Set(missing)
        while true {
            let message = try await channel.receiveMessage()
            if message.op == .commit { 
                guard message.head == manifest.head else { throw SyncError.headMismatch }
                break
            }
            guard message.op == .put, let path = message.path, outstanding.contains(path), let file = byPath[path],
                  message.sha256 == file.sha256, message.size == file.size
            else { throw SyncError.unexpectedMessage }
            let writer = try library.stagingWriter(for: file)
            do {
                while writer.remaining > 0 {
                    guard case .chunk(let data) = try await channel.receive() else { throw SyncError.unexpectedMessage }
                    try writer.append(data)
                }
                try writer.finish()
            } catch {
                writer.abort()
                throw error
            }
            outstanding.remove(path)
            report.receivedFiles += 1
            report.receivedBytes += file.size
            await delegate.progress(pairID: pairID, receivedFiles: report.receivedFiles, totalFiles: missing.count)
        }
        guard outstanding.isEmpty else { throw SyncError.missingFile }

        report.summary = try library.commit(manifest, source: await delegate.source(forPair: pairID))
        report.committed = true
        var committed = SyncMessage(.committed)
        committed.head = manifest.head
        try await channel.send(committed)
        // 等对方说再见（或直接断开）再关，避免对方还没读到确认就被掐断
        _ = try? await channel.receiveMessage()
    }
}
