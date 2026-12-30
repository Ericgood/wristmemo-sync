import Foundation
import Network
import Testing
@testable import SyncKit

/// 协议流程：手机端和 Mac 端用内存管道对接，不经过网络。
struct ProtocolTests {
    let directory = TemporaryDirectory()
    var libraryRoot: URL { directory.url.appendingPathComponent("WristMemo") }
    let pairID = "aabbccddeeff0011"
    let key = Data(repeating: 5, count: 32)

    @Test func connectionErrorsKeepTheirCause() {
        #expect(NetworkChannel.syncError(from: .posix(.ENETDOWN), reason: .localNetworkDenied) == SyncError("local_network_denied"))
        #expect(NetworkChannel.syncError(from: .posix(.ETIMEDOUT)) == .timeout)
        #expect(NetworkChannel.syncError(from: .posix(.EACCES)) == SyncError("permission_denied"))
        #expect(NetworkChannel.syncError(from: .posix(.ENETDOWN)) == SyncError("network_unavailable"))
        #expect(NetworkChannel.syncError(from: .posix(.EHOSTUNREACH)) == .unreachable)
    }

    /// 起一个 Mac 端会话，返回手机这头的通道和会话结束后的报告。
    func session(_ host: TestHost) -> (channel: MemoryChannel, report: Task<SyncSessionReport, Never>) {
        let (phone, mac) = MemoryChannel.pair()
        return (phone, Task { await SyncServer.serve(channel: mac, delegate: host) })
    }

    @discardableResult
    func push(_ source: MemorySource, host: TestHost) async throws -> (SyncPushResult, SyncSessionReport) {
        let (channel, report) = session(host)
        let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "测试 iPhone")
        let result = try await SyncClient.transfer(over: channel, peerHead: peer.head, source: source)
        return (result, await report.value)
    }

    @Test func pairingThenFirstPushInOneConnection() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        let offer = PairingOffer.make(macID: "mac-1", hosts: ["test.local"], port: 47_321)
        await host.add(offer: offer)
        let newKey = SyncCrypto.randomBytes(32)
        let source = MemorySource([dayOne: "# 第一天\n", dayOneJSON: "{}\n"])

        let (channel, report) = session(host)
        let peer = try await SyncClient.pair(over: channel, offer: offer, deviceName: "Eric 的 iPhone", deviceID: "phone-1", newKey: newKey)
        #expect(peer.name == "测试 Mac")
        #expect(peer.hosts == ["test.local", "192.168.1.5"])
        #expect(peer.port == 47_321)
        #expect(peer.head == SyncManifest.empty.head)
        let result = try await SyncClient.transfer(over: channel, peerHead: peer.head, source: source)
        #expect(result.sentFiles == 2)
        #expect(!result.alreadyUpToDate)

        let finished = await report.value
        #expect(finished.newlyPaired)
        #expect(finished.committed)
        #expect(finished.error == nil)
        #expect(finished.receivedFiles == 2)
        // 一次性配对信息作废，换成手机给的长期密钥
        #expect(await host.pendingOffer(forPair: offer.pairID) == nil)
        #expect(await host.key(forPair: offer.pairID) == newKey)
        #expect(text(at: libraryRoot.appendingPathComponent(dayOne)) == "# 第一天\n")
        #expect(LibraryStore(root: libraryRoot).manifestInfo()?.source.deviceName == "Eric 的 iPhone")
    }

    @Test func decliningTheConfirmationSendsNothingAndLeavesTheOfferUnused() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        let offer = PairingOffer.make(macID: "mac-1", hosts: ["test.local"], port: 1)
        await host.add(offer: offer)
        let (channel, report) = session(host)
        await #expect(throws: SyncError.declined) {
            _ = try await SyncClient.pair(over: channel, offer: offer, deviceName: "X", deviceID: "x", newKey: SyncCrypto.randomBytes(32)) { name in
                // 确认框里显示的是对方报的电脑名
                #expect(name == "测试 Mac")
                return false
            }
        }
        channel.close()
        let finished = await report.value
        #expect(!finished.newlyPaired)
        #expect(await host.pendingOffer(forPair: offer.pairID) != nil)
        #expect(await host.key(forPair: offer.pairID) == nil)
    }

    @Test func cancellingTheCallerStopsAStalledSessionPromptly() async throws {
        // 对面一直不说话；外面的任务被取消（比如后台时间用完）后应该马上返回，而不是等到时限
        let (phone, mac) = MemoryChannel.pair()
        let started = Date()
        let task = Task {
            try await withSyncDeadline(seconds: 30, channel: phone) {
                try await SyncClient.hello(over: phone, pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), deviceName: "X")
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        _ = await task.result
        #expect(Date().timeIntervalSince(started) < 3)
        mac.close()
    }

    @Test func pairingOfferCannotBeUsedTwice() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        let offer = PairingOffer.make(macID: "mac-1", hosts: ["test.local"], port: 1)
        await host.add(offer: offer)
        let (first, firstReport) = session(host)
        _ = try await SyncClient.pair(over: first, offer: offer, deviceName: "A", deviceID: "a", newKey: SyncCrypto.randomBytes(32))
        first.close()
        _ = await firstReport.value

        let (second, secondReport) = session(host)
        await #expect(throws: SyncError.pairingClosed) {
            _ = try await SyncClient.pair(over: second, offer: offer, deviceName: "B", deviceID: "b", newKey: SyncCrypto.randomBytes(32))
        }
        #expect(await secondReport.value.error == "pairing_closed")
    }

    @Test func pairingWithWrongOneTimeKeyFails() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        let offer = PairingOffer.make(macID: "mac-1", hosts: ["test.local"], port: 1)
        await host.add(offer: offer)
        let forged = PairingOffer(pairID: offer.pairID, key: SyncCrypto.randomBytes(32), macID: "mac-1", hosts: ["test.local"], port: 1)
        let (channel, report) = session(host)
        await #expect(throws: SyncError.badProof) {
            _ = try await SyncClient.pair(over: channel, offer: forged, deviceName: "X", deviceID: "x", newKey: SyncCrypto.randomBytes(32))
        }
        #expect(await report.value.error == "bad_proof")
        // 真的那份配对信息还在，没被冒牌的消耗掉
        #expect(await host.pendingOffer(forPair: offer.pairID) != nil)
        #expect(await host.key(forPair: offer.pairID) == nil)
    }

    @Test func phoneStatusIsOptionalAndDoesNotChangeFileIdentity() throws {
        let legacy = try SyncMessage.decode(Data(#"{"op":"manifest","files":[]}"#.utf8))
        #expect(legacy.phoneStatus == nil)
        let status = PhoneStatus(pendingCount: 2, latestRecordingAt: "2026-10-25T01:00:00Z")
        let manifest = SyncManifest(files: [], phoneStatus: status)
        #expect(manifest.head == SyncManifest.empty.head)
        let library = LibraryStore(root: libraryRoot)
        let source = LibrarySource(deviceName: "测试手机", deviceID: "phone")
        try library.commit(.empty, source: source, now: Date(timeIntervalSince1970: 100))
        let before = library.manifestInfo()?.updatedAt
        try library.commit(manifest, source: source, now: Date(timeIntervalSince1970: 200))
        #expect(library.currentManifest().phoneStatus == status)
        #expect(library.manifestInfo()?.updatedAt == before)
        #expect(library.manifestInfo()?.phoneStatusAt != before)
        #expect(throws: SyncError.invalidManifest) {
            try SyncManifest(files: [], phoneStatus: .init(pendingCount: -1, latestRecordingAt: nil)).validate()
        }
        #expect(throws: SyncError.invalidManifest) {
            try SyncManifest(files: [], phoneStatus: .init(pendingCount: 1, latestRecordingAt: "bad")).validate()
        }
        // 新批次缺文件时，不能先覆盖上一次成功同步的手机状态。
        let missing = MemorySource([dayOne: "测试"]).syncManifest.files
        #expect(throws: SyncError.missingFile) {
            try library.commit(SyncManifest(files: missing, phoneStatus: .init(pendingCount: 0, latestRecordingAt: nil)), source: source)
        }
        #expect(library.currentManifest().phoneStatus == status)
        try library.commit(.empty, source: source)
        #expect(library.currentManifest().phoneStatus == nil)
    }

    @Test func secondPushWithSameContentTransfersNothing() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        let source = MemorySource([dayOne: "一", dayTwo: "二"])
        let (first, _) = try await push(source, host: host)
        #expect(first.sentFiles == 2)

        let (second, report) = try await push(source, host: host)
        #expect(second.alreadyUpToDate)
        #expect(second.sentFiles == 0)
        #expect(report.upToDate)
        #expect(!report.committed)
    }

    @Test func onlyChangedFilesAreSentAndRemovedOnesAreArchived() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        try await push(MemorySource([dayOne: "一", dayOneJSON: "{}", dayTwo: "二"]), host: host)

        let (result, report) = try await push(MemorySource([dayOne: "一", dayTwo: "二（补了下午的转写）"]), host: host)
        #expect(result.sentFiles == 1)
        #expect(result.sentBytes == Data("二（补了下午的转写）".utf8).count)
        #expect(report.summary?.written == [dayTwo])
        #expect(report.summary?.archived == [dayOneJSON])
        #expect(text(at: libraryRoot.appendingPathComponent(dayTwo)) == "二（补了下午的转写）")
        #expect(!FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent(dayOneJSON).path))
    }

    @Test func largeFileIsSentInChunks() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        let big = String(repeating: "转写内容。", count: 80_000)
        let (result, report) = try await push(MemorySource([dayOne: big]), host: host)
        #expect(result.sentBytes == Data(big.utf8).count)
        #expect(result.sentBytes > SyncClient.chunkLength * 4)
        #expect(report.committed)
        #expect(text(at: libraryRoot.appendingPathComponent(dayOne)) == big)
    }

    @Test func unknownPairAndWrongKeyAreRejected() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)

        let (stranger, strangerReport) = session(host)
        await #expect(throws: SyncError.unknownPair) {
            _ = try await SyncClient.hello(over: stranger, pairID: "0000000000000000", key: key, deviceName: "X")
        }
        #expect(await strangerReport.value.error == "unknown_pair")

        let (impostor, impostorReport) = session(host)
        await #expect(throws: SyncError.badProof) {
            _ = try await SyncClient.hello(over: impostor, pairID: pairID, key: Data(repeating: 6, count: 32), deviceName: "X")
        }
        #expect(await impostorReport.value.error == "bad_proof")
        #expect(!FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent("manifest.json").path))
    }

    @Test func interruptedTransferResumesWithoutResendingFinishedFiles() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        let source = MemorySource([dayOne: "一", dayTwo: "二"])
        let manifest = source.syncManifest

        // 第一次：只发完一个文件就断线
        let (channel, report) = session(host)
        let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "测试 iPhone")
        #expect(peer.head != manifest.head)
        var announce = SyncMessage(.manifest)
        announce.files = manifest.files
        announce.head = manifest.head
        try await channel.send(announce)
        let need = try await channel.receiveMessage()
        #expect(need.paths?.count == 2)
        let first = try #require(manifest.byPath[dayOne])
        var put = SyncMessage(.put)
        put.path = first.path
        put.sha256 = first.sha256
        put.size = first.size
        try await channel.send(put)
        try await channel.send(.chunk(Data("一".utf8)))
        // 发一个没有后续的 put，确认前一个文件已被对方收完，再断开
        let second = try #require(manifest.byPath[dayTwo])
        put.path = second.path
        put.sha256 = second.sha256
        put.size = second.size
        try await channel.send(put)
        channel.close()
        let interrupted = await report.value
        #expect(!interrupted.committed)
        #expect(interrupted.receivedFiles == 1)
        // 没提交，文件夹里看不到半截的内容
        #expect(!FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent(dayOne).path))

        // 第二次：只需要补另一个
        let (result, finished) = try await push(source, host: host)
        #expect(result.sentFiles == 1)
        #expect(finished.committed)
        #expect(text(at: libraryRoot.appendingPathComponent(dayOne)) == "一")
        #expect(text(at: libraryRoot.appendingPathComponent(dayTwo)) == "二")
    }

    @Test func maliciousManifestPathIsRejected() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        let (channel, report) = session(host)
        _ = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "X")
        let evil = SyncManifest(files: [SyncFile(path: "../../outside.md", sha256: String(repeating: "a", count: 64), size: 1)])
        var announce = SyncMessage(.manifest)
        announce.files = evil.files
        announce.head = evil.head
        try await channel.send(announce)
        await #expect(throws: SyncError.invalidPath) { _ = try await channel.receiveMessage() }
        #expect(await report.value.error == "invalid_path")
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("outside.md").path))
    }

    @Test func corruptedContentIsRejectedAndNothingIsCommitted() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        let honest = MemorySource([dayOne: "真实内容"])
        // 清单说的是「真实内容」，实际发过去的是别的字节（长度相同）
        struct Tampering: SyncSource {
            let manifestValue: SyncManifest
            func manifest() async throws -> SyncManifest { manifestValue }
            func data(for file: SyncFile) async throws -> Data { Data(repeating: 0x41, count: file.size) }
        }
        let (channel, report) = session(host)
        let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "X")
        await #expect(throws: SyncError.hashMismatch) {
            _ = try await SyncClient.transfer(over: channel, peerHead: peer.head, source: Tampering(manifestValue: honest.syncManifest))
        }
        let finished = await report.value
        #expect(finished.error == "hash_mismatch")
        #expect(!finished.committed)
        #expect(!FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent(dayOne).path))
    }

    @Test func sourceChangingUnderneathStopsThePush() async throws {
        let host = TestHost(libraryRoot: libraryRoot)
        await host.add(key: key, pairID: pairID)
        struct Shrinking: SyncSource {
            func manifest() async throws -> SyncManifest {
                SyncManifest(files: [SyncFile(path: dayOne, sha256: String(repeating: "a", count: 64), size: 10)])
            }
            func data(for file: SyncFile) async throws -> Data { Data("短".utf8) }
        }
        let (channel, _) = session(host)
        let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "X")
        await #expect(throws: SyncError.sizeMismatch) {
            _ = try await SyncClient.transfer(over: channel, peerHead: peer.head, source: Shrinking())
        }
        channel.close()
    }

    @Test func deadlineClosesAStalledSession() async throws {
        let (phone, mac) = MemoryChannel.pair()
        // 对面一直不说话
        await #expect(throws: SyncError.self) {
            _ = try await withSyncDeadline(seconds: 0.2, channel: phone) {
                try await SyncClient.hello(over: phone, pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), deviceName: "X")
            }
        }
        mac.close()
    }
}

/// 真实的 TLS 连接（本机回环）：验证加密参数、多把密钥共用一个监听端、密钥不对连不上。
struct NetworkLoopbackTests {
    let directory = TemporaryDirectory()

    /// 起一个本机监听端，挂上给定的密钥。
    func listener(keys: [(pairID: String, key: Data)], host: TestHost) async throws -> (NWListener, Int) {
        let parameters = SyncNetwork.parameters(keys: keys)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { connection in
            let channel = NetworkChannel(connection: connection)
            Task {
                guard (try? await channel.start(timeout: 5)) != nil else { return }
                await SyncServer.serve(channel: channel, delegate: host)
            }
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "test.listener"))
        }
        return (listener, port)
    }

    @Test func twoPairedPhonesShareOneListenerEachWithItsOwnKey() async throws {
        let host = TestHost(libraryRoot: directory.url.appendingPathComponent("WristMemo"))
        let first = ("1111111111111111", SyncCrypto.randomBytes(32))
        let second = ("2222222222222222", SyncCrypto.randomBytes(32))
        await host.add(key: first.1, pairID: first.0)
        await host.add(key: second.1, pairID: second.0)
        let (listener, port) = try await listener(keys: [first, second], host: host)
        defer { listener.cancel() }

        for (pairID, key) in [first, second] {
            let channel = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pairID, key: key, timeout: 5)
            let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "iPhone")
            #expect(peer.name == "测试 Mac")
            channel.close()
        }
    }

    @Test func pushOverRealTLSWritesTheLibrary() async throws {
        let root = directory.url.appendingPathComponent("WristMemo")
        let host = TestHost(libraryRoot: root)
        let pair = ("3333333333333333", SyncCrypto.randomBytes(32))
        await host.add(key: pair.1, pairID: pair.0)
        let (listener, port) = try await listener(keys: [pair], host: host)
        defer { listener.cancel() }

        let big = String(repeating: "今天下午和同事讨论了发布安排。", count: 30_000)
        let source = MemorySource([dayOne: big, dayOneJSON: "{}\n"])
        let channel = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pair.0, key: pair.1, timeout: 5)
        let result = try await withSyncDeadline(seconds: 20, channel: channel) {
            let peer = try await SyncClient.hello(over: channel, pairID: pair.0, key: pair.1, deviceName: "iPhone")
            return try await SyncClient.transfer(over: channel, peerHead: peer.head, source: source)
        }
        channel.close()
        #expect(result.sentFiles == 2)
        #expect(text(at: root.appendingPathComponent(dayOne)) == big)
        #expect(LibraryStore(root: root).currentManifest().head == source.syncManifest.head)
    }

    @Test func wrongKeyOrUnknownIdentityCannotEvenConnect() async throws {
        let host = TestHost(libraryRoot: directory.url.appendingPathComponent("WristMemo"))
        let pair = ("4444444444444444", SyncCrypto.randomBytes(32))
        let (listener, port) = try await listener(keys: [pair], host: host)
        defer { listener.cancel() }

        await #expect(throws: SyncError("handshake_failed")) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pair.0, key: SyncCrypto.randomBytes(32), timeout: 5)
        }
        await #expect(throws: SyncError("handshake_failed")) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: "9999999999999999", key: pair.1, timeout: 5)
        }
    }

    @Test func aPreviousConnectionDoesNotLetAWrongKeyIn() async throws {
        // 先用正确的密钥连一次，再用错的密钥连：不能靠上一次缓存的会话混进来
        let host = TestHost(libraryRoot: directory.url.appendingPathComponent("WristMemo"))
        let pair = ("6666666666666666", SyncCrypto.randomBytes(32))
        await host.add(key: pair.1, pairID: pair.0)
        let (listener, port) = try await listener(keys: [pair], host: host)
        defer { listener.cancel() }

        let good = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pair.0, key: pair.1, timeout: 5)
        _ = try await SyncClient.hello(over: good, pairID: pair.0, key: pair.1, deviceName: "iPhone")
        good.close()
        await #expect(throws: SyncError("handshake_failed")) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pair.0, key: SyncCrypto.randomBytes(32), timeout: 5)
        }
        await #expect(throws: SyncError("handshake_failed")) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: "7777777777777777", key: pair.1, timeout: 5)
        }
    }

    @Test func nobodyListeningIsReportedAsUnreachable() async throws {
        await #expect(throws: SyncError.unreachable) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: 1, pairID: "5555555555555555", key: SyncCrypto.randomBytes(32), timeout: 3)
        }
    }
}
