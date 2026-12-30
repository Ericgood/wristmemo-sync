import Foundation
import Network
import SyncKit

/// 后台接收服务：开着端口等已配对的手机连进来，把推来的记录写进文件夹。
/// 不轮询、不主动联网；配置、配对有变化时由 `wristmemo` 的其他命令发信号让它重新读取。
public actor SyncDaemon: SyncServerDelegate {
    private struct PairingSession {
        var token: String
        var expiresAt: Date
        var pairIDs: Set<String>
        var state = "waiting"
        var deviceName: String?
        var receivedFiles = 0
        var totalFiles = 0
    }

    static let maxSessions = 8
    static let sessionTimeout: TimeInterval = 900
    static let pageLinger: TimeInterval = 120

    public let paths: AppPaths
    private let log: @Sendable (String) -> Void
    /// 测试时只在回环上监听
    private let loopbackOnly: Bool
    private var config: Config?
    private var pairs = PairStore()
    private var pending: PendingPairing?
    private var session: PairingSession?
    private var listener: NWListener?
    private var listenerGeneration = 0
    private var page: PairingPageServer?
    private var state = DaemonState()
    private var activeSessions = 0
    private var lastStateWrite = Date.distantPast

    public init(paths: AppPaths, loopbackOnly: Bool = false, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.paths = paths
        self.loopbackOnly = loopbackOnly
        self.log = log
    }

    public func start() async {
        try? paths.prepare()
        state.pid = getpid()
        state.executable = DaemonState.executablePath(of: getpid())
        state.startedAt = Date()
        log("start version=\(WristMemoVersion.current) pid=\(state.pid)")
        await reload()
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        page?.stop()
        page = nil
        state.listening = false
        // 退出后不留进程号，免得别的命令把信号发给后来占用这个号的进程
        state.pid = 0
        writeState(force: true)
    }

    public func currentState() -> DaemonState { state }

    /// 重新读配置、配对记录和待配对信息，并按最新的密钥重开监听。
    public func reload() async {
        config = Config.load(paths)
        pairs = PairStore.load(paths)
        if let loaded = PendingPairing.load(paths), loaded.isValid() {
            if session?.token != loaded.token || session?.state != "waiting" {
                await beginPairing(loaded)
            }
            pending = loaded
        } else {
            if PendingPairing.load(paths) != nil { PendingPairing.clear(paths) }
            pending = nil
            if session?.state == "waiting" { expirePairing(token: session?.token ?? "") }
        }
        state.pairs = state.pairs.filter { pairs.record(pairID: $0.key) != nil }
        restartListener()
        writeState(force: true)
    }

    // MARK: - 监听

    private func restartListener() {
        listener?.cancel()
        listener = nil
        listenerGeneration += 1
        let generation = listenerGeneration
        state.listening = false
        state.listenError = nil

        guard let config else {
            state.listenError = "not_set_up"
            return
        }
        state.port = config.port
        var keys = pairs.pairs.map { (pairID: $0.pairID, key: $0.key) }
        if session?.state == "waiting", let pending { keys += pending.offers.map { (pairID: $0.pairID, key: $0.key) } }
        // 没有任何已配对设备、也没在等配对时不开端口
        guard !keys.isEmpty else { return }
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: config.port)) else {
            state.listenError = "bad_port"
            return
        }

        let parameters = SyncNetwork.parameters(keys: keys)
        parameters.allowLocalEndpointReuse = true
        // 只接受本地网络里的连接
        parameters.acceptLocalOnly = true
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        do {
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                Task { await self.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] newState in
                Task { await self?.listenerChanged(newState, generation: generation) }
            }
            listener.start(queue: DispatchQueue(label: "wristmemo.sync.listener"))
            self.listener = listener
        } catch {
            listenerFailed("listen_failed", generation: generation)
        }
    }

    private func listenerChanged(_ newState: NWListener.State, generation: Int) {
        guard generation == listenerGeneration else { return }
        switch newState {
        case .ready:
            state.listening = true
            state.listenError = nil
            log("listening port=\(state.port) pairs=\(pairs.pairs.count) pairing=\(session?.state ?? "none")")
            writeState(force: true)
        case .failed(let error):
            if case .posix(let code) = error, code == .EADDRINUSE {
                listenerFailed("port_in_use", generation: generation)
            } else {
                listenerFailed("listen_failed", generation: generation)
            }
        default: break
        }
    }

    /// 端口被占或监听出错：记下原因，过一会儿再试。
    private func listenerFailed(_ reason: String, generation: Int) {
        guard generation == listenerGeneration else { return }
        listener?.cancel()
        listener = nil
        state.listening = false
        state.listenError = reason
        log("listen error=\(reason) port=\(state.port)")
        writeState(force: true)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            await self?.retryListener(generation: generation)
        }
    }

    private func retryListener(generation: Int) {
        guard generation == listenerGeneration, listener == nil else { return }
        restartListener()
    }

    private func accept(_ connection: NWConnection) async {
        guard activeSessions < Self.maxSessions else { return connection.cancel() }
        activeSessions += 1
        let channel = NetworkChannel(connection: connection)
        do {
            try await channel.start(timeout: 10)
        } catch {
            // 密钥不对的连接在握手阶段就失败，到不了这里之后的任何逻辑
            activeSessions -= 1
            log("connection failed: \((error as? SyncError)?.code ?? "internal_error")")
            return
        }
        // 超时就关连接；会话自己会收尾并给出报告（里面有是哪一对设备），不会丢信息
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(Self.sessionTimeout * 1_000_000_000))
                channel.close()
            } catch {}
        }
        let report = await SyncServer.serve(channel: channel, delegate: self)
        watchdog.cancel()
        activeSessions -= 1
        await finish(report)
    }

    private func finish(_ report: SyncSessionReport) async {
        if let pairID = report.pairID, let record = pairs.record(pairID: pairID) {
            var pairState = state.pairs[pairID] ?? DaemonState.PairState()
            pairState.lastAttemptAt = Date()
            pairState.lastError = report.error
            if report.error == nil, report.committed || report.upToDate {
                pairState.lastSyncAt = Date()
                pairState.lastReceivedFiles = report.receivedFiles
            }
            state.pairs[pairID] = pairState
            if report.committed {
                let library = LibraryStore(root: URL(fileURLWithPath: record.libraryPath, isDirectory: true))
                let changed = (try? SearchIndex(library: library).refresh()) ?? -1
                log("indexed days=\(changed)")
            }
            if var session, session.pairIDs.contains(pairID), session.state == "paired" {
                // 配对已经成立；首次同步没传完时如实说，手机之后会自动接着传
                session.state = report.error == nil && (report.committed || report.upToDate) ? "done" : "sync_failed"
                self.session = session
                schedulePageStop(token: session.token)
            }
        }
        log("session pair=\(report.pairID?.prefix(6) ?? "-") paired=\(report.newlyPaired) committed=\(report.committed) "
            + "upToDate=\(report.upToDate) files=\(report.receivedFiles) bytes=\(report.receivedBytes) "
            + "archived=\(report.summary?.archived.count ?? 0) conflicts=\(report.summary?.conflicts.count ?? 0) error=\(report.error ?? "none")")
        writeState(force: true)
    }

    // MARK: - 配对

    private func beginPairing(_ pending: PendingPairing) async {
        page?.stop()
        page = nil
        session = PairingSession(token: pending.token, expiresAt: pending.expiresAt, pairIDs: Set(pending.offers.map(\.pairID)))
        do {
            let server = try PairingPageServer(pending: pending, computerName: HostAddresses.computerName()) { [weak self] in
                await self?.pairingStatus() ?? PairingStatus(state: "expired", deviceName: nil, receivedFiles: 0, totalFiles: 0, secondsLeft: 0)
            }
            state.pairing = DaemonState.Pairing(state: "waiting", pagePort: try await server.start(), expiresAt: pending.expiresAt, id: pending.id)
            page = server
        } catch {
            state.pairing = DaemonState.Pairing(state: "waiting", pagePort: nil, expiresAt: pending.expiresAt, id: pending.id)
            log("pairing page failed")
        }
        log("pairing waiting")
        let token = pending.token
        let delay = max(0, pending.expiresAt.timeIntervalSinceNow)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await self?.expirePairing(token: token)
        }
    }

    private func expirePairing(token: String) {
        guard var session, session.token == token, session.state == "waiting" else { return }
        session.state = "expired"
        self.session = session
        pending = nil
        PendingPairing.clear(paths)
        log("pairing expired")
        restartListener()
        schedulePageStop(token: token)
        writeState(force: true)
    }

    private func schedulePageStop(token: String) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pageLinger * 1_000_000_000))
            await self?.stopPage(token: token)
        }
    }

    private func stopPage(token: String) {
        guard session?.token == token, session?.state != "waiting" else { return }
        page?.stop()
        page = nil
        state.pairing?.pagePort = nil
        writeState(force: true)
    }

    func pairingStatus() -> PairingStatus {
        guard let session else { return PairingStatus(state: "expired", deviceName: nil, receivedFiles: 0, totalFiles: 0, secondsLeft: 0) }
        return PairingStatus(
            state: session.state, deviceName: session.deviceName, receivedFiles: session.receivedFiles, totalFiles: session.totalFiles,
            secondsLeft: max(0, Int(session.expiresAt.timeIntervalSinceNow))
        )
    }

    // MARK: - SyncServerDelegate

    public func key(forPair pairID: String) async -> Data? {
        pairs.record(pairID: pairID)?.key
    }

    public func pendingOffer(forPair pairID: String) async -> PairingOffer? {
        guard session?.state == "waiting", let pending, pending.isValid() else { return nil }
        return pending.offers.first { $0.pairID == pairID }
    }

    public func completePairing(offer: PairingOffer, newKey: Data, deviceName: String, deviceID: String) async throws {
        guard let config else { throw SyncError.libraryUnavailable }
        // 再确认一次配对信息还有效：两条连接同时拿着同一份配对信息来时，只有先到的那条能成
        guard session?.state == "waiting", let pending, pending.isValid(), pending.offers.contains(where: { $0.pairID == offer.pairID }) else {
            throw SyncError.pairingClosed
        }
        let record = PairRecord(
            pairID: offer.pairID, key: newKey, deviceName: deviceName, deviceID: deviceID, pairedAt: Date(),
            libraryPath: pairs.libraryPath(forDeviceID: deviceID, pairID: offer.pairID, defaultPath: config.libraryPath)
        )
        pairs.add(record)
        try pairs.save(paths)
        // 一次性配对信息到此作废
        self.pending = nil
        PendingPairing.clear(paths)
        session?.state = "paired"
        session?.deviceName = deviceName
        log("paired pair=\(offer.pairID.prefix(6))")
        // 马上换上长期密钥、撤掉一次性密钥（已经建立的连接不受影响）。
        // 不等这次会话结束再换：会话万一卡住超时，手机之后就再也连不上了
        restartListener()
        writeState(force: true)
    }

    public func hostInfo() async -> SyncHostInfo {
        SyncHostInfo(name: HostAddresses.computerName(), deviceID: config?.macID ?? "", hosts: HostAddresses.candidates().hosts,
                     port: config?.port ?? AppPaths.defaultPort)
    }

    public func library(forPair pairID: String) async throws -> LibraryStore {
        guard let record = pairs.record(pairID: pairID) else { throw SyncError.unknownPair }
        let library = LibraryStore(root: URL(fileURLWithPath: record.libraryPath, isDirectory: true))
        do {
            try library.prepare()
        } catch {
            throw SyncError.libraryUnavailable
        }
        return library
    }

    public func source(forPair pairID: String) async -> LibrarySource {
        let record = pairs.record(pairID: pairID)
        return LibrarySource(deviceName: record?.deviceName ?? "iPhone", deviceID: record?.deviceID ?? "")
    }

    public func progress(pairID: String, receivedFiles: Int, totalFiles: Int) async {
        guard session?.pairIDs.contains(pairID) == true else { return }
        session?.receivedFiles = receivedFiles
        session?.totalFiles = totalFiles
        writeState(force: false)
    }

    // MARK: - 状态文件

    /// 进度更新很密，非强制写入时最多半秒写一次。
    private func writeState(force: Bool) {
        if let session {
            var pairing = state.pairing ?? DaemonState.Pairing(state: session.state)
            pairing.state = session.state
            pairing.deviceName = session.deviceName
            pairing.receivedFiles = session.receivedFiles
            pairing.totalFiles = session.totalFiles
            pairing.expiresAt = session.expiresAt
            state.pairing = pairing
        }
        guard force || Date().timeIntervalSince(lastStateWrite) > 0.5 else { return }
        lastStateWrite = Date()
        state.save(paths)
    }
}
