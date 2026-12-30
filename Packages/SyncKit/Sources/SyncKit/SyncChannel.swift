import Foundation
import Network

/// 一条已经建立好的双向通道。真实实现是 TLS 连接，测试里用内存管道。
public protocol SyncChannel: Sendable {
    func send(_ frame: SyncFrame) async throws
    func receive() async throws -> SyncFrame
    func close()
}

extension SyncChannel {
    public func send(_ message: SyncMessage) async throws {
        try await send(.message(try message.encoded()))
    }

    /// 收一条 JSON 消息。对方报错时直接抛出对方给的错误码。
    public func receiveMessage() async throws -> SyncMessage {
        guard case .message(let data) = try await receive(), let message = try? SyncMessage.decode(data) else {
            throw SyncError.unexpectedMessage
        }
        if message.op == .error {
            let code = (message.error ?? "").filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }.prefix(64)
            throw SyncError(code.isEmpty ? "remote_error" : String(code))
        }
        return message
    }
}

/// 给一段同步操作加总时限：超时就关掉通道，卡在收发上的调用会随之失败。
/// 外面的任务被取消时（比如系统的后台时间用完了）也立刻关通道，否则收发不响应取消，会一直挂到对方断开。
public func withSyncDeadline<T: Sendable>(
    seconds: TimeInterval, channel: any SyncChannel, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                channel.close()
                throw SyncError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw SyncError.timeout }
            return result
        }
    } onCancel: {
        channel.close()
    }
}

// MARK: - 内存管道（测试用）

/// 一对互相连通的内存通道，不经过网络，用来测协议本身。
public final class MemoryChannel: SyncChannel {
    private let incoming: FrameQueue
    private let outgoing: FrameQueue

    private init(incoming: FrameQueue, outgoing: FrameQueue) {
        self.incoming = incoming
        self.outgoing = outgoing
    }

    public static func pair() -> (MemoryChannel, MemoryChannel) {
        let first = FrameQueue(), second = FrameQueue()
        return (MemoryChannel(incoming: first, outgoing: second), MemoryChannel(incoming: second, outgoing: first))
    }

    public func send(_ frame: SyncFrame) async throws {
        // 走一遍编码和解码，和真实连接保持一致
        var decoder = SyncFrameDecoder()
        decoder.append(frame.encoded())
        guard let decoded = try decoder.next() else { throw SyncError.unexpectedMessage }
        try outgoing.push(decoded)
    }

    public func receive() async throws -> SyncFrame {
        try await incoming.pop()
    }

    public func close() {
        incoming.close()
        outgoing.close()
    }
}

private final class FrameQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [SyncFrame] = []
    private var waiter: CheckedContinuation<SyncFrame, Error>?
    private var closed = false

    func push(_ frame: SyncFrame) throws {
        let waiting: CheckedContinuation<SyncFrame, Error>? = try lock.withLock {
            guard !closed else { throw SyncError.connectionClosed }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            frames.append(frame)
            return nil
        }
        waiting?.resume(returning: frame)
    }

    func pop() async throws -> SyncFrame {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<SyncFrame, Error>? = lock.withLock {
                if !frames.isEmpty { return .success(frames.removeFirst()) }
                if closed { return .failure(SyncError.connectionClosed) }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func close() {
        let waiting: CheckedContinuation<SyncFrame, Error>? = lock.withLock {
            closed = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(throwing: SyncError.connectionClosed)
    }
}

// MARK: - 真实连接

/// 基于 Network.framework 的 TLS 连接。同一时间只应有一个任务在收、一个任务在发。
public final class NetworkChannel: SyncChannel, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "wristmemo.sync.channel")
    private let lock = NSLock()
    private var decoder = SyncFrameDecoder()
    private var startContinuation: CheckedContinuation<Void, Error>?

    public init(connection: NWConnection) {
        self.connection = connection
    }

    /// 启动连接并等到握手完成。密钥不对、对方不在线都会在这里失败。
    public func start(timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { startContinuation = continuation }
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: self?.finishStart(nil)
                    case .failed(let error), .waiting(let error):
                        guard let self else { return }
                        self.finishStart(Self.syncError(from: error, reason: self.connection.currentPath?.unsatisfiedReason))
                    case .cancelled: self?.finishStart(SyncError.connectionClosed)
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finishStart(SyncError.timeout) }
                // 还没开始等就已经被取消的情况
                if Task.isCancelled { finishStart(SyncError.connectionClosed) }
            }
        } onCancel: {
            finishStart(SyncError.connectionClosed)
        }
    }

    private func finishStart(_ error: SyncError?) {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { startContinuation = nil }
            return startContinuation
        }
        guard let continuation else { return }
        if let error {
            connection.cancel()
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    static func syncError(from error: NWError, reason: NWPath.UnsatisfiedReason? = nil) -> SyncError {
        if reason == .localNetworkDenied { return SyncError("local_network_denied") }
        switch error {
        case .tls: return SyncError("handshake_failed")
        case .posix(.ETIMEDOUT): return .timeout
        case .posix(.EACCES), .posix(.EPERM): return SyncError("permission_denied")
        case .posix(.ENETDOWN), .posix(.ENETUNREACH): return SyncError("network_unavailable")
        default: return .unreachable
        }
    }

    public func send(_ frame: SyncFrame) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame.encoded(), completion: .contentProcessed { error in
                if error == nil {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SyncError.connectionClosed)
                }
            })
        }
    }

    public func receive() async throws -> SyncFrame {
        while true {
            if let frame = try lock.withLock({ try decoder.next() }) { return frame }
            let data = try await receiveData()
            lock.withLock { decoder.append(data) }
        }
    }

    private func receiveData() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, _ in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: SyncError.connectionClosed)
                }
            }
        }
    }

    public func close() {
        connection.cancel()
    }
}

public enum SyncNetwork {
    /// 只允许 TLS 1.2 的 ECDHE-PSK（ChaCha20-Poly1305）：双方靠共享密钥互相认证，有前向保密，不回退明文。
    /// 苹果的网络框架里预共享密钥只支持 TLS 1.2。一个监听端可以同时挂多把密钥（每对设备一把）。
    public static func parameters(keys: [(pairID: String, key: Data)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        // 不做会话恢复：否则连过一次的客户端可以凭缓存的会话跳过密钥校验，解绑之后还能连上
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        if let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(options, suite)
        }
        for entry in keys {
            sec_protocol_options_add_pre_shared_key(
                options,
                dispatchData(SyncCrypto.tlsKey(from: entry.key)),
                dispatchData(Data(SyncCrypto.tlsIdentity(pairID: entry.pairID).utf8))
            )
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // 只走局域网：不让系统改用蜂窝网络去连
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    public static func connect(host: String, port: Int, pairID: String, key: Data, timeout: TimeInterval) async throws -> NetworkChannel {
        // 只连局域网里的地址：二维码或对方报来的地址不可信，不能被引到公网上去
        guard SyncHost.isLocal(host) else { throw SyncError.unreachable }
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else { throw SyncError.unreachable }
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: endpointPort, using: parameters(keys: [(pairID, key)])
        )
        let channel = NetworkChannel(connection: connection)
        try await channel.start(timeout: timeout)
        return channel
    }

    private static func dispatchData(_ data: Data) -> __DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) as __DispatchData }
    }
}
