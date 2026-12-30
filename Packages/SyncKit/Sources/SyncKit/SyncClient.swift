import Foundation

/// 手机这边提供数据的来源：先给清单，Mac 说缺哪个再给哪个文件的内容。
public protocol SyncSource: Sendable {
    func manifest() async throws -> SyncManifest
    func data(for file: SyncFile) async throws -> Data
}

/// 对方（Mac）的信息：握手后得到，手机存下来供下次连接用。
public struct SyncPeerInfo: Equatable, Sendable {
    public let name: String
    public let deviceID: String
    public let hosts: [String]
    public let port: Int
    /// Mac 上已经完整落盘的清单指纹
    public let head: String
}

public struct SyncPushResult: Equatable, Sendable {
    public let head: String
    public let sentFiles: Int
    public let sentBytes: Int
    /// 指纹本来就一样，什么都没传
    public let alreadyUpToDate: Bool
}

public struct SyncProgress: Equatable, Sendable {
    public let sentFiles: Int
    public let totalFiles: Int
    public let sentBytes: Int
    public let totalBytes: Int
}

/// 手机端的协议流程。连接由调用方建立（真实网络或测试管道）。
public enum SyncClient {
    static let chunkLength = 256 * 1024

    /// 已配对设备报到：证明自己持有这一对的密钥，拿到 Mac 的当前状态。
    public static func hello(over channel: any SyncChannel, pairID: String, key: Data, deviceName: String) async throws -> SyncPeerInfo {
        let (nonce, _) = try await challenge(from: channel)
        var hello = SyncMessage(.hello)
        hello.proto = SyncMessage.protocolVersion
        hello.pairID = pairID
        hello.proof = SyncCrypto.proof(key: key, nonce: nonce, pairID: pairID)
        hello.deviceName = deviceName
        try await channel.send(hello)
        return try peerInfo(from: try await channel.receiveMessage(), expecting: .welcome)
    }

    /// 首次配对：用二维码里的一次性密钥证明身份，并把以后要用的长期密钥交给 Mac。成功后同一条连接可以直接开始传。
    /// `confirm` 在真正配对之前被调用，参数是对方报的电脑名；返回 false 就放弃，什么都不会发给对方。
    public static func pair(
        over channel: any SyncChannel, offer: PairingOffer, deviceName: String, deviceID: String, newKey: Data,
        confirm: (@Sendable (String) async -> Bool)? = nil
    ) async throws -> SyncPeerInfo {
        let (nonce, hostName) = try await challenge(from: channel)
        if let confirm, !(await confirm(hostName)) { throw SyncError.declined }
        var pair = SyncMessage(.pair)
        pair.proto = SyncMessage.protocolVersion
        pair.pairID = offer.pairID
        pair.proof = SyncCrypto.proof(key: offer.key, nonce: nonce, pairID: offer.pairID)
        pair.deviceName = deviceName
        pair.deviceID = deviceID
        pair.newKey = newKey
        try await channel.send(pair)
        return try peerInfo(from: try await channel.receiveMessage(), expecting: .paired)
    }

    /// 报到之后的传输：即使文件相同也要提交手机快照，并等 Mac 确认落盘。
    public static func transfer(
        over channel: any SyncChannel, peerHead: String, source: any SyncSource,
        progress: (@Sendable (SyncProgress) -> Void)? = nil
    ) async throws -> SyncPushResult {
        let manifest = try await source.manifest()
        let head = manifest.head
        if head == peerHead, manifest.phoneStatus == nil {
            try? await channel.send(SyncMessage(.bye))
            return SyncPushResult(head: head, sentFiles: 0, sentBytes: 0, alreadyUpToDate: true)
        }

        var announce = SyncMessage(.manifest)
        announce.files = manifest.files
        announce.phoneStatus = manifest.phoneStatus
        announce.head = head
        try await channel.send(announce)

        let need = try await channel.receiveMessage()
        guard need.op == .need, let paths = need.paths else { throw SyncError.unexpectedMessage }
        let byPath = manifest.byPath
        let wanted = try paths.map { path -> SyncFile in
            guard let file = byPath[path] else { throw SyncError.invalidPath }
            return file
        }
        let totalBytes = wanted.reduce(0) { $0 + $1.size }
        var sentBytes = 0
        for (index, file) in wanted.enumerated() {
            let data = try await source.data(for: file)
            // 清单生成之后文件又变了：这次不传了，下次同步会带上新的清单
            guard data.count == file.size else { throw SyncError.sizeMismatch }
            var put = SyncMessage(.put)
            put.path = file.path
            put.sha256 = file.sha256
            put.size = file.size
            try await channel.send(put)
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkLength, data.count)
                try await channel.send(.chunk(data.subdata(in: offset..<end)))
                offset = end
            }
            sentBytes += data.count
            progress?(SyncProgress(sentFiles: index + 1, totalFiles: wanted.count, sentBytes: sentBytes, totalBytes: totalBytes))
        }

        var commit = SyncMessage(.commit)
        commit.head = head
        try await channel.send(commit)
        let committed = try await channel.receiveMessage()
        guard committed.op == .committed, committed.head == head else { throw SyncError.headMismatch }
        try? await channel.send(SyncMessage(.bye))
        return SyncPushResult(head: head, sentFiles: wanted.count, sentBytes: sentBytes, alreadyUpToDate: head == peerHead && wanted.isEmpty)
    }

    private static func challenge(from channel: any SyncChannel) async throws -> (nonce: Data, hostName: String) {
        let challenge = try await channel.receiveMessage()
        guard challenge.op == .challenge, let nonce = challenge.nonce, nonce.count == SyncCrypto.nonceLength else {
            throw SyncError.unexpectedMessage
        }
        guard challenge.proto == SyncMessage.protocolVersion else { throw SyncError.unsupportedProtocol }
        return (nonce, String((challenge.deviceName ?? "Mac").prefix(64)))
    }

    private static func peerInfo(from message: SyncMessage, expecting op: SyncMessage.Op) throws -> SyncPeerInfo {
        guard message.op == op, let head = message.head else { throw SyncError.unexpectedMessage }
        return SyncPeerInfo(
            name: String((message.deviceName ?? "Mac").prefix(64)),
            deviceID: String((message.deviceID ?? "").prefix(64)),
            hosts: Array((message.hosts ?? []).filter { !$0.isEmpty && $0.count <= 255 }.prefix(8)),
            port: message.port ?? 0,
            head: head
        )
    }
}
