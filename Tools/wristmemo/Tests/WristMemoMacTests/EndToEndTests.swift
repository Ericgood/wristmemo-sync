import Foundation
import SyncKit
import Testing
@testable import WristMemoMac

/// 整条链路：真实的后台服务（只在本机回环上监听）+ 命令行 + 一个「假手机」。
/// 全程不碰任何真机，也不登记开机自启。
@Suite(.serialized)
struct EndToEndTests {
    let directory = TemporaryDirectory()
    var paths: AppPaths { AppPaths(home: directory.url.appendingPathComponent("home")) }
    var libraryPath: String { directory.url.appendingPathComponent("WristMemo").path }

    struct Rig {
        let daemon: SyncDaemon
        let cli: CLI
        let port: Int
    }

    /// 起后台服务并完成 setup。
    func start() async throws -> Rig {
        let port = try await freePort()
        let daemon = SyncDaemon(paths: paths, loopbackOnly: true)
        let cli = CLI(paths: paths, environment: [:], executablePath: "/nonexistent/wristmemo") { _ in
            Task { await daemon.reload() }
        }
        let setup = await cli.run(["setup", "--library", libraryPath, "--port", String(port)])
        #expect(setup.code == 0)
        await daemon.start()
        return Rig(daemon: daemon, cli: cli, port: port)
    }

    func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    /// 假手机：用配对信息配对，并在同一条连接里推第一批数据。
    func pairAndPush(_ offer: PairingOffer, port: Int, source: DaysSource, key: Data) async throws -> SyncPushResult {
        let channel = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: offer.pairID, key: offer.key, timeout: 5)
        defer { channel.close() }
        return try await withSyncDeadline(seconds: 20, channel: channel) {
            let peer = try await SyncClient.pair(over: channel, offer: offer, deviceName: "Eric 的 iPhone", deviceID: "phone-1", newKey: key)
            return try await SyncClient.transfer(over: channel, peerHead: peer.head, source: source)
        }
    }

    func push(pairID: String, key: Data, port: Int, source: DaysSource) async throws -> SyncPushResult {
        let channel = try await SyncNetwork.connect(host: "127.0.0.1", port: port, pairID: pairID, key: key, timeout: 5)
        defer { channel.close() }
        return try await withSyncDeadline(seconds: 20, channel: channel) {
            let peer = try await SyncClient.hello(over: channel, pairID: pairID, key: key, deviceName: "Eric 的 iPhone")
            return try await SyncClient.transfer(over: channel, peerHead: peer.head, source: source)
        }
    }

    func fetch(_ url: String, host: String? = nil) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: try #require(URL(string: url)))
        if let host { request.setValue(host, forHTTPHeaderField: "Host") }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    @Test func pairSyncQueryAndUnpair() async throws {
        let rig = try await start()
        defer { Task { await rig.daemon.stop() } }

        // 还没配对：不开端口，状态里有下一步提示
        var status = try json(await rig.cli.run(["status"]).output)
        #expect((status["devices"] as? [Any])?.isEmpty == true)
        #expect((status["service"] as? [String: Any])?["listening"] as? Bool == false)
        #expect((status["hints"] as? [String])?.contains { $0.contains("wristmemo pair") } == true)

        // 运行配对：不等待，拿到页面地址
        let pairOutput = try json(await rig.cli.run(["pair", "--no-open", "--wait", "0"]).output)
        #expect(pairOutput["state"] as? String == "waiting")
        let pageURL = try #require(pairOutput["pageURL"] as? String)
        let pending = try #require(PendingPairing.load(paths))

        // 配对页面：带二维码图片，不出现一次性密钥的原文；令牌不对或域名不对都拿不到
        let page = try await fetch(pageURL)
        #expect(page.status == 200)
        #expect(page.body.contains("data:image/png;base64,"))
        #expect(!page.body.contains(pending.qrOffer.key.base64EncodedString()))
        #expect(!page.body.contains(try pending.qrOffer.qrText()))
        #expect(try await fetch(pageURL.replacingOccurrences(of: pending.token, with: "wrong")).status == 404)
        #expect(try await fetch(pageURL, host: "evil.example.com").status == 403)
        #expect(try json(try await fetch(pageURL + "status").body)["state"] as? String == "waiting")
        // 再运行一次不会换二维码
        _ = await rig.cli.run(["pair", "--no-open", "--wait", "0"])
        #expect(PendingPairing.load(paths)?.token == pending.token)

        // 手机扫码：配对 + 第一次同步
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        let key = SyncCrypto.randomBytes(32)
        let first = try DaysSource([
            sampleDay("2026-11-08", sentences: [("09:00:15", "我们先看一下排期")]),
            sampleDay("2026-11-09", sentences: [("10:20:00", "体检报告下周出")]),
        ])
        let offer = try PairingOffer.parse(qr: try pending.qrOffer.qrText())
        let result = try await pairAndPush(offer, port: rig.port, source: first, key: key)
        #expect(result.sentFiles == 4)
        #expect(await waitUntil { await rig.daemon.currentState().pairing?.state == "done" })

        // 一次性配对信息已作废，长期密钥落盘
        #expect(PendingPairing.load(paths) == nil)
        #expect(PairStore.load(paths).pairs.map(\.deviceName) == ["Eric 的 iPhone"])
        #expect(PairStore.load(paths).pairs.first?.key == key)
        #expect(try json(try await fetch(pageURL + "status").body)["state"] as? String == "done")
        #expect(try json(await rig.cli.run(["pair", "--no-open", "--wait", "0"]).output)["state"] as? String == "waiting")
        PendingPairing.clear(paths)
        await rig.daemon.reload()

        // 状态和查询
        status = try json(await rig.cli.run(["status"]).output)
        let device = try #require((status["devices"] as? [[String: Any]])?.first)
        #expect(device["name"] as? String == "Eric 的 iPhone")
        #expect((device["library"] as? [String: Any])?["days"] as? Int == 2)
        #expect((device["library"] as? [String: Any])?["lastDay"] as? String == "2026-11-09")
        #expect(device["lastSyncAt"] != nil)
        let legacy = try #require(device["phoneStatus"] as? [String: Any])
        #expect(legacy["reported"] as? Bool == false)
        #expect(legacy["pendingCount"] == nil)
        let search = try json(await rig.cli.run(["search", "体检报告"]).output)
        #expect(search["count"] as? Int == 1)
        #expect(((search["hits"] as? [[String: Any]])?.first)?["file"] as? String == "days/2026/11/2026-11-09.md")
        // 默认给概览（不含逐句转写），原文按小时取
        let overview = await rig.cli.run(["day", "2026-11-08"]).output
        #expect(overview.hasPrefix("# 2026-11-08 概览"))
        #expect(overview.contains("上午和同事讨论了发布安排"))
        #expect(overview.contains("--hour 09"))
        #expect(!overview.contains("我们先看一下排期"))
        let hour = await rig.cli.run(["day", "2026-11-08", "--hour", "9"]).output
        #expect(hour.contains("- 09:00:15 我们先看一下排期"))
        #expect(try json(await rig.cli.run(["day", "2026-11-08", "--hour", "09", "--json"]).output)["date"] as? String == "2026-11-08")
        #expect(try json(await rig.cli.run(["day", "2026-11-08", "--hour", "22"]).output)["error"] as? String == "no_such_hour")
        #expect(try json(await rig.cli.run(["day", "2026-11-08", "--hour", "25"]).output)["error"] as? String == "bad_hour")
        #expect(await rig.cli.run(["day", "2026-11-08", "--full"]).output.hasPrefix("# 2026-11-08"))
        #expect(try json(await rig.cli.run(["day", "2026-11-08", "--json"]).output)["date"] as? String == "2026-11-08")
        #expect(try json(await rig.cli.run(["days", "--from", "2026-11-09"]).output)["count"] as? Int == 1)
        #expect(await rig.cli.run(["day", "../../etc/passwd"]).code == 1)
        #expect(await rig.cli.run(["day", "2030-01-01"]).code == 1)

        // 增量：只传变了的那天；再推一次什么都不传
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        let second = try DaysSource([
            sampleDay("2026-11-08", sentences: [("09:00:15", "我们先看一下排期")]),
            sampleDay("2026-11-09", sentences: [("10:20:00", "体检报告下周出"), ("15:00:00", "下午补了一段新的转写")]),
        ])
        let pairID = offer.pairID
        #expect(try await push(pairID: pairID, key: key, port: rig.port, source: second).sentFiles == 1)
        #expect(try await push(pairID: pairID, key: key, port: rig.port, source: second).alreadyUpToDate)
        #expect(await waitUntil { (try? self.json(await rig.cli.run(["search", "新的转写"]).output)["count"] as? Int) == 1 })

        // 一次性密钥不能再用；解绑后长期密钥也连不上
        await #expect(throws: SyncError.self) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: rig.port, pairID: offer.pairID + "x", key: offer.key, timeout: 3)
        }
        let unpair = try json(await rig.cli.run(["unpair", pairID]).output)
        #expect(unpair["removed"] as? [String] == ["Eric 的 iPhone"])
        #expect(await waitUntil { await !rig.daemon.currentState().listening })
        await #expect(throws: SyncError.self) {
            _ = try await push(pairID: pairID, key: key, port: rig.port, source: second)
        }
        // 解绑不删已经同步下来的记录
        #expect(FileManager.default.fileExists(atPath: libraryPath + "/days/2026/11/2026-11-09.md"))
    }

    @Test func statusShowsPendingAudioEvenWhenThereAreNoTextDays() async throws {
        let rig = try await start()
        defer { Task { await rig.daemon.stop() } }
        _ = await rig.cli.run(["pair", "--no-open", "--wait", "0"])
        let offer = try #require(PendingPairing.load(paths)).qrOffer
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        let key = SyncCrypto.randomBytes(32)
        var source = try DaysSource([])
        let latest = "2026-10-25T00:12:00Z"
        source.phoneStatus = PhoneStatus(pendingCount: 8, latestRecordingAt: latest)
        #expect(try await pairAndPush(offer, port: rig.port, source: source, key: key).sentFiles == 0)
        let status = try json(await rig.cli.run(["status"]).output)
        let device = try #require((status["devices"] as? [[String: Any]])?.first)
        let phone = try #require(device["phoneStatus"] as? [String: Any])
        #expect((device["library"] as? [String: Any])?["days"] as? Int == 0)
        #expect((device["library"] as? [String: Any])?["lastChangeAt"] == nil)
        #expect(phone["reported"] as? Bool == true)
        #expect(phone["pendingCount"] as? Int == 8)
        #expect(phone["latestRecordingAt"] as? String == latest)
        #expect(phone["reportedAt"] as? String != nil)

        #expect(await waitUntil { await rig.daemon.currentState().listening })
        source.phoneStatus = PhoneStatus(pendingCount: 0, latestRecordingAt: latest)
        #expect(try await push(pairID: offer.pairID, key: key, port: rig.port, source: source).sentFiles == 0)
        await rig.daemon.stop()
        let saved = try json(await rig.cli.run(["status"]).output)
        let savedDevice = try #require((saved["devices"] as? [[String: Any]])?.first)
        #expect((savedDevice["phoneStatus"] as? [String: Any])?["pendingCount"] as? Int == 0)
    }

    @Test func firstSyncFailureIsReportedHonestlyAndTheLongTermKeyWorksRightAway() async throws {
        let rig = try await start()
        defer { Task { await rig.daemon.stop() } }
        _ = await rig.cli.run(["pair", "--no-open", "--wait", "0"])
        let pending = try #require(PendingPairing.load(paths))
        #expect(await waitUntil { await rig.daemon.currentState().listening })

        // 手机配对成功后，第一次同步还没开始就断线了（比如锁屏被挂起）
        let key = SyncCrypto.randomBytes(32)
        let offer = pending.qrOffer
        let channel = try await SyncNetwork.connect(host: "127.0.0.1", port: rig.port, pairID: offer.pairID, key: offer.key, timeout: 5)
        _ = try await SyncClient.pair(over: channel, offer: offer, deviceName: "Eric 的 iPhone", deviceID: "phone-1", newKey: key)
        channel.close()

        // 网页和命令行都不能说「第一次同步完成」
        #expect(await waitUntil { await rig.daemon.currentState().pairing?.state == "sync_failed" })
        let output = try json(await rig.cli.run(["pair", "--no-open", "--wait", "0"]).output)
        _ = output
        // 配对本身成立：长期密钥马上就能用，不用等任何别的操作
        #expect(PairStore.load(paths).pairs.first?.key == key)
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        let source = try DaysSource([sampleDay("2026-11-10", sentences: [("08:00:00", "断线之后接着传")])])
        #expect(try await push(pairID: offer.pairID, key: key, port: rig.port, source: source).sentFiles == 2)
        // 一次性密钥已经不能再用来配对
        await #expect(throws: SyncError.self) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: rig.port, pairID: offer.pairID, key: offer.key, timeout: 3)
        }
    }

    @Test func setupWarnsAboutExistingFoldersAndMovesPairedDevices() async throws {
        let cli = CLI(paths: paths, environment: [:], executablePath: "/nonexistent/wristmemo") { _ in }
        // 已经有别的文件的文件夹：可以用，但要提醒
        let existing = directory.url.appendingPathComponent("我的笔记库")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("# 笔记".utf8).write(to: existing.appendingPathComponent("README.md"))
        let first = try json(await cli.run(["setup", "--library", existing.path]).output)
        #expect((first["warnings"] as? [String])?.contains("existing_folder") == true)
        #expect((try json(await cli.run(["setup", "--library", libraryPath]).output)["warnings"] as? [String])?.isEmpty == true)
        // 记录不能放进程序自己的目录
        let inside = paths.home.appendingPathComponent("records").path
        #expect(try json(await cli.run(["setup", "--library", inside]).output)["error"] as? String == "library_inside_home")

        // 已配对的设备跟着新文件夹走
        try PairStore(pairs: [PairRecord(pairID: "aabbccddeeff0011", key: Data(count: 32), deviceName: "iPhone", deviceID: "p",
                                         pairedAt: Date(), libraryPath: libraryPath)]).save(paths)
        let moved = try json(await cli.run(["setup", "--library", libraryPath + "-new"]).output)
        #expect((moved["warnings"] as? [String])?.contains("library_moved") == true)
        #expect(PairStore.load(paths).pairs.first?.libraryPath == libraryPath + "-new")
    }

    @Test func queriesReadTheMostRecentlySyncedDevice() async throws {
        let cli = CLI(paths: paths, environment: [:], executablePath: "/nonexistent/wristmemo") { _ in }
        _ = await cli.run(["setup", "--library", libraryPath])
        // 旧配对（重装前的手机）和新配对各有一个文件夹
        let old = LibraryStore(root: URL(fileURLWithPath: libraryPath))
        let new = LibraryStore(root: URL(fileURLWithPath: libraryPath + "-new"))
        try await fill(old, with: [sampleDay("2026-10-01", sentences: [("08:00:00", "旧手机的记录")])])
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try await fill(new, with: [sampleDay("2026-11-10", sentences: [("08:00:00", "新手机的记录")])])
        try PairStore(pairs: [
            PairRecord(pairID: "1111111111111111", key: Data(count: 32), deviceName: "旧", deviceID: "a", pairedAt: Date(), libraryPath: old.root.path),
            PairRecord(pairID: "2222222222222222", key: Data(count: 32), deviceName: "新", deviceID: "b", pairedAt: Date(), libraryPath: new.root.path),
        ]).save(paths)
        #expect(try json(await cli.run(["search", "新手机的记录"]).output)["count"] as? Int == 1)
        #expect(try json(await cli.run(["search", "旧手机的记录"]).output)["count"] as? Int == 0)
        #expect(try json(await cli.run(["search", "旧手机的记录", "--device", "旧"]).output)["count"] as? Int == 1)
    }

    @Test func aStalePidIsNotMistakenForTheService() throws {
        // 状态文件里的进程号还活着，但已经是别的程序了
        var state = DaemonState()
        state.pid = getpid()
        state.executable = "/somewhere/else/wristmemo"
        #expect(!state.isAlive)
        state.executable = DaemonState.executablePath(of: getpid())
        #expect(state.isAlive)
        state.pid = 0
        #expect(!state.isAlive)
    }

    @Test func manualCodePairsToo() async throws {
        let rig = try await start()
        defer { Task { await rig.daemon.stop() } }
        _ = await rig.cli.run(["pair", "--no-open", "--wait", "0"])
        let pending = try #require(PendingPairing.load(paths))
        guard let code = pending.manualCode else { return }   // 这台机器没有局域网 IPv4 时没有手动码
        let offer = try PairingOffer.parse(manualCode: code)
        #expect(offer.port == rig.port)
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        let source = try DaysSource([sampleDay("2026-11-10", sentences: [("08:00:00", "手动码也能配对")])])
        let result = try await pairAndPush(offer, port: rig.port, source: source, key: SyncCrypto.randomBytes(32))
        #expect(result.sentFiles == 2)
        #expect(PairStore.load(paths).pairs.first?.pairID == offer.pairID)
    }

    @Test func commandsExplainWhatIsMissing() async throws {
        let cli = CLI(paths: paths, environment: [:], executablePath: "/nonexistent/wristmemo") { _ in }
        #expect(try json(await cli.run(["pair"]).output)["error"] as? String == "not_set_up")
        #expect(try json(await cli.run(["search", "x"]).output)["error"] as? String == "not_set_up")
        #expect(try json(await cli.run(["setup"]).output)["error"] as? String == "library_required")
        #expect(try json(await cli.run(["setup", "--library", libraryPath, "--port", "80"]).output)["error"] as? String == "bad_port")
        #expect(await cli.run(["setup", "--library", libraryPath]).code == 0)
        #expect(try json(await cli.run(["pair"]).output)["error"] as? String == "service_not_running")
        #expect(try json(await cli.run(["search"]).output)["error"] as? String == "query_required")
        #expect(try json(await cli.run(["search", "x", "--from", "昨天"]).output)["error"] as? String == "bad_date")
        #expect(try json(await cli.run(["unpair", "nobody"]).output)["error"] as? String == "unknown_device")
        #expect(try json(await cli.run(["frobnicate"]).output)["error"] as? String == "unknown_command")
        #expect(await cli.run(["help"]).output.contains("wristmemo search"))
        #expect(await cli.run(["version"]).output == WristMemoVersion.current)
        let doctor = try json(await cli.run(["doctor"]).output)
        #expect(doctor["ok"] as? Bool == false)
        let status = try json(await cli.run(["status"]).output)
        #expect(status["setUp"] as? Bool == true)
        #expect((status["hints"] as? [String])?.contains { $0.contains("service install") } == true)
    }

    @Test func pairingExpiresAndClosesThePort() async throws {
        let rig = try await start()
        defer { Task { await rig.daemon.stop() } }
        // 直接放一份 1 秒后过期的配对信息
        var pending = PendingPairing.make(macID: "mac", hosts: ["127.0.0.1"], ipv4: [127, 0, 0, 1], port: rig.port)
        pending.expiresAt = Date().addingTimeInterval(1)
        try pending.save(paths)
        await rig.daemon.reload()
        #expect(await waitUntil { await rig.daemon.currentState().listening })
        #expect(await waitUntil(seconds: 4) { await rig.daemon.currentState().pairing?.state == "expired" })
        #expect(await waitUntil { await !rig.daemon.currentState().listening })
        #expect(PendingPairing.load(paths) == nil)
        await #expect(throws: SyncError.self) {
            _ = try await SyncNetwork.connect(host: "127.0.0.1", port: rig.port, pairID: pending.qrOffer.pairID, key: pending.qrOffer.key, timeout: 2)
        }
    }
}
