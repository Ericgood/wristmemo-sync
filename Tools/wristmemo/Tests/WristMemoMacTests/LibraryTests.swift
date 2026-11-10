import Foundation
import SyncKit
import Testing
@testable import WristMemoMac

struct SearchIndexTests {
    let directory = TemporaryDirectory()
    var library: LibraryStore { LibraryStore(root: directory.url.appendingPathComponent("WristMemo")) }

    func filled() async throws -> SearchIndex {
        try await fill(library, with: [
            sampleDay("2026-11-08", sentences: [("09:00:15", "我们先看一下排期"), ("09:03:40", "周五之前要把同步做完")]),
            sampleDay("2026-11-09", review: "下午去了医院体检。", sentences: [("10:20:00", "体检报告下周出"), ("10:21:30", "顺便买了咖啡")]),
        ])
        let index = try SearchIndex(library: library)
        try index.refresh()
        return index
    }

    @Test func findsLongAndShortChineseTerms() async throws {
        let index = try await filled()
        let long = try index.search("体检报告")
        #expect(long.map(\.text) == ["体检报告下周出"])
        #expect(long.first?.date == "2026-11-09")
        #expect(long.first?.time == "10:20:00")
        #expect(long.first?.kind == "transcript")
        #expect(long.first?.file == "days/2026/11/2026-11-09.md")
        // 两个字的词全文索引帮不上，走逐条比对
        #expect(try index.search("咖啡").map(\.text) == ["顺便买了咖啡"])
        #expect(try index.search("排期").count == 3)
        #expect(try index.search("不存在的词语").isEmpty)
        #expect(try index.search("   ").isEmpty)
    }

    @Test func allTermsMustMatchAndNewestComesFirst() async throws {
        let index = try await filled()
        #expect(try index.search("周五 同步").map(\.text) == ["周五之前要把同步做完"])
        #expect(try index.search("周五 咖啡").isEmpty)
        let both = try index.search("发布安排")
        #expect(both.map(\.date) == ["2026-11-09", "2026-11-08"])
        #expect(both.allSatisfy { $0.kind == "summary" })
    }

    @Test func filtersByDateAndKindAndLimit() async throws {
        let index = try await filled()
        #expect(try index.search("发布安排", from: "2026-11-09").map(\.date) == ["2026-11-09"])
        #expect(try index.search("发布安排", to: "2026-11-08").map(\.date) == ["2026-11-08"])
        #expect(try index.search("排期", kinds: ["scene"]).allSatisfy { $0.kind == "scene" })
        #expect(try index.search("医院", kinds: ["review"]).map(\.text) == ["下午去了医院体检。"])
        #expect(try index.search("发布安排", limit: 1).count == 1)
    }

    @Test func specialCharactersAreSearchedLiterally() async throws {
        try await fill(library, with: [sampleDay("2026-11-10", sentences: [("08:00:00", "折扣是 50% 而不是 5_0"), ("08:01:00", "他说\"明天见\"然后走了")])])
        let index = try SearchIndex(library: library)
        try index.refresh()
        #expect(try index.search("0%").count == 1)
        #expect(try index.search("5_").count == 1)
        #expect(try index.search("\"明天见\"").count == 1)
        #expect(try index.search("x' OR '1'='1").isEmpty)
    }

    @Test func refreshOnlyRebuildsChangedDaysAndDropsRemovedOnes() async throws {
        let index = try await filled()
        #expect(try index.refresh() == 0)
        try await fill(library, with: [sampleDay("2026-11-09", review: nil, sentences: [("10:20:00", "改成后天出报告")])])
        #expect(try index.refresh() == 1)
        #expect(try index.search("体检报告").isEmpty)
        #expect(try index.search("后天出报告").count == 1)
        // 11 月 8 日已经从清单里消失
        #expect(try index.search("排期").allSatisfy { $0.date == "2026-11-09" })
    }

    @Test func concurrentRefreshesDoNotIndexADayTwice() async throws {
        // 后台服务刚落盘在刷新索引，命令行同时也在刷新
        try await fill(library, with: [
            sampleDay("2026-11-08", sentences: [("09:00:15", "只应该出现一次的句子")]),
            sampleDay("2026-11-09", sentences: [("10:20:00", "另一天")]),
        ])
        let library = library
        _ = try SearchIndex(library: library)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            _ = try? SearchIndex(library: library).refresh()
        }
        #expect(try SearchIndex(library: library).search("只应该出现一次的句子").count == 1)
    }

    @Test func deletedIndexIsRebuiltFromFiles() async throws {
        _ = try await filled()
        try FileManager.default.removeItem(at: library.internalDirectory.appendingPathComponent("index.sqlite"))
        let rebuilt = try SearchIndex(library: library)
        #expect(try rebuilt.refresh() == 2)
        #expect(try rebuilt.search("咖啡").count == 1)
    }
}

struct LibraryReaderTests {
    let directory = TemporaryDirectory()
    var library: LibraryStore { LibraryStore(root: directory.url.appendingPathComponent("WristMemo")) }

    @Test func listsDaysNewestFirstWithCounts() async throws {
        try await fill(library, with: [
            sampleDay("2026-11-08", sentences: [("09:00:15", "一"), ("09:03:40", "二")]),
            sampleDay("2026-11-09", review: nil, sentences: [("10:20:00", "三")]),
        ])
        let reader = LibraryReader(library: library)
        #expect(reader.dates() == ["2026-11-09", "2026-11-08"])
        let days = reader.days()
        #expect(days.map(\.sentences) == [1, 2])
        #expect(days.map(\.hasReview) == [false, true])
        #expect(days.first?.file == "days/2026/11/2026-11-09.md")
        #expect(reader.days(from: "2026-11-09").count == 1)
        #expect(reader.days(to: "2026-11-08").map(\.date) == ["2026-11-08"])
        #expect(reader.markdown("2026-11-08")?.hasPrefix("# 2026-11-08") == true)
        #expect(reader.document("2026-11-09")?.hours.first?.segments.first?.pieces.first?.text == "三")
        #expect(reader.markdown("2026-01-01") == nil)
    }

    @Test func lowConfidenceSentencesAreMarkedInHourDetail() {
        var day = sampleDay("2026-11-08", sentences: [("09:00:15", "清楚的一句"), ("09:01:00", "含糊的一句")])
        day.hours[0].segments[0].pieces[1].confidence = 0.4
        let detail = LibraryReader.hourDetail(day, hour: "09")
        #expect(detail?.contains("- 09:00:15 清楚的一句\n") == true)
        #expect(detail?.contains("- 09:01:00 含糊的一句（听不清）") == true)
        #expect(LibraryReader.hourDetail(day, hour: "10") == nil)
        let overview = LibraryReader.overview(day)
        #expect(overview.contains("转写：2 句"))
        #expect(overview.contains("[meeting / me] 排期会（小王）"))
        #expect(!overview.contains("清楚的一句"))
    }

    @Test(arguments: ["../../etc/passwd", "2026-11-9", "2026/11/09", "", "abcd-ef-gh", "2026-11-09/../x"])
    func rejectsAnythingThatIsNotADate(text: String) {
        #expect(!LibraryReader.isDate(text))
        #expect(LibraryReader(library: library).markdown(text) == nil)
    }
}

struct StoreTests {
    let directory = TemporaryDirectory()
    var paths: AppPaths { AppPaths(home: directory.url.appendingPathComponent("home")) }

    @Test func filesAreOwnerOnly() throws {
        try Config(libraryPath: "/tmp/x").save(paths)
        try PairStore(pairs: [PairRecord(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), deviceName: "iPhone", deviceID: "p",
                                         pairedAt: Date(), libraryPath: "/tmp/x")]).save(paths)
        for url in [paths.config, paths.pairs] {
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
        #expect(PairStore.load(paths).pairs.first?.key == Data(repeating: 1, count: 32))
        #expect(Config.load(paths)?.port == AppPaths.defaultPort)
    }

    @Test func homeCanBeOverriddenByEnvironment() {
        #expect(AppPaths.resolve(environment: ["WRISTMEMO_HOME": "/tmp/wm-home"]).home.path == "/tmp/wm-home")
        #expect(AppPaths.resolve(environment: [:]).home.path.hasSuffix("Library/Application Support/WristMemo"))
    }

    @Test func libraryPathChoiceForNewPairs() {
        func record(_ pairID: String, device: String, path: String) -> PairRecord {
            PairRecord(pairID: pairID, key: Data(count: 32), deviceName: device, deviceID: device, pairedAt: Date(), libraryPath: path)
        }
        var store = PairStore()
        #expect(store.libraryPath(forDeviceID: "a", pairID: "1111111111111111", defaultPath: "/lib") == "/lib")
        store.add(record("1111111111111111", device: "a", path: "/lib"))
        // 第二台手机用自己的文件夹
        #expect(store.libraryPath(forDeviceID: "b", pairID: "2222222222222222", defaultPath: "/lib") == "/lib-222222")
        // 同一台手机重新配对：沿用原来的文件夹，旧配对作废
        #expect(store.libraryPath(forDeviceID: "a", pairID: "3333333333333333", defaultPath: "/lib") == "/lib")
        store.add(record("3333333333333333", device: "a", path: "/lib"))
        #expect(store.pairs.map(\.pairID) == ["3333333333333333"])
    }

    @Test func pendingPairingCarriesQrAndManualOffers() throws {
        let now = Date()
        let pending = PendingPairing.make(macID: "mac", hosts: ["a.local", "192.168.1.5"], ipv4: [192, 168, 1, 5], port: 47_321, now: now)
        #expect(pending.isValid(now: now.addingTimeInterval(299)))
        #expect(!pending.isValid(now: now.addingTimeInterval(301)))
        #expect(pending.offers.count == 2)
        #expect(pending.qrOffer.key != pending.manualOffer?.key)
        let parsed = try PairingOffer.parse(manualCode: try #require(pending.manualCode))
        #expect(parsed.pairID == pending.manualOffer?.pairID)
        #expect(parsed.key == pending.manualOffer?.key)
        // 没有 IPv4 时不提供手动码
        #expect(PendingPairing.make(macID: "mac", hosts: ["a.local"], ipv4: nil, port: 1).manualCode == nil)
    }

    @Test func warnsAboutCloudAndProtectedFolders() {
        let home = NSHomeDirectory()
        #expect(HostAddresses.libraryWarnings(for: "\(home)/WristMemo").isEmpty)
        #expect(HostAddresses.libraryWarnings(for: "\(home)/Documents/WristMemo").contains("protected_folder"))
        #expect(HostAddresses.libraryWarnings(for: "\(home)/Library/Mobile Documents/com~apple~CloudDocs/WristMemo") == ["cloud_folder"])
        #expect(HostAddresses.libraryWarnings(for: "\(home)/Library/CloudStorage/Dropbox/x") == ["cloud_folder"])
        // 开了 iCloud「桌面与文稿」同步时，文稿和桌面也算云盘
        let fake = directory.url.appendingPathComponent("fakehome").path
        #expect(HostAddresses.libraryWarnings(for: "\(fake)/Documents/WristMemo", home: fake) == ["protected_folder"])
        try? FileManager.default.createDirectory(atPath: "\(fake)/Library/Mobile Documents/com~apple~CloudDocs/Documents", withIntermediateDirectories: true)
        #expect(HostAddresses.libraryWarnings(for: "\(fake)/Documents/WristMemo", home: fake) == ["cloud_folder", "protected_folder"])
        #expect(HostAddresses.libraryWarnings(for: "\(fake)/Desktop/WristMemo", home: fake) == ["protected_folder"])
        #expect(HostAddresses.libraryWarnings(for: "\(fake)/WristMemo", home: fake).isEmpty)
    }

    @Test func launchAgentPlistRunsServeAndKeepsAlive() throws {
        let data = try LaunchAgent.plist(label: "test.label", binary: "/x/wristmemo", paths: paths, customHome: true)
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "test.label")
        #expect(plist["ProgramArguments"] as? [String] == ["/x/wristmemo", "serve"])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect((plist["EnvironmentVariables"] as? [String: String])?["WRISTMEMO_HOME"] == paths.home.path)
        let plain = try LaunchAgent.plist(label: "test.label", binary: "/x/wristmemo", paths: paths, customHome: false)
        #expect((try PropertyListSerialization.propertyList(from: plain, format: nil) as? [String: Any])?["EnvironmentVariables"] == nil)
        #expect(LaunchAgent.label(environment: [:]) == AppPaths.defaultLabel)
        #expect(LaunchAgent.label(environment: ["WRISTMEMO_LABEL": "a.b-c"]) == "a.b-c")
        #expect(LaunchAgent.label(environment: ["WRISTMEMO_LABEL": "bad label; rm"]) == AppPaths.defaultLabel)
    }

    @Test func qrCodeIsAPng() throws {
        let png = try #require(QRCode.png(for: "WM1.example"))
        #expect(png.prefix(4) == Data([0x89, 0x50, 0x4e, 0x47]))
    }
}
