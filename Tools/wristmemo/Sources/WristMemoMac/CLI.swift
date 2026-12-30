import Foundation
import SyncKit

/// 命令行参数：位置参数和 `--名字 值` / `--开关`。
struct Arguments {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    static let flagNames: Set<String> = ["json", "no-open", "all", "help", "full", "reopen"]

    init(_ raw: [String]) {
        var iterator = raw.makeIterator()
        while let argument = iterator.next() {
            if argument.hasPrefix("--") {
                let name = String(argument.dropFirst(2))
                if Self.flagNames.contains(name) {
                    flags.insert(name)
                } else if let value = iterator.next() {
                    options[name] = value
                }
            } else {
                positional.append(argument)
            }
        }
    }
}

/// `wristmemo` 除 `serve` 以外的所有命令。结果一律是 JSON，方便 AI 助手读；出错时返回非零并给出 `error` 和 `hint`。
public struct CLI: Sendable {
    public let paths: AppPaths
    public let environment: [String: String]
    /// 当前这个可执行文件的路径（登记后台服务时用）
    public let executablePath: String
    /// 通知后台服务重新读取配置；默认给它发 SIGHUP，测试里换成直接调用
    public let notifyDaemon: @Sendable (pid_t) -> Void

    public init(paths: AppPaths = .resolve(), environment: [String: String] = ProcessInfo.processInfo.environment,
                executablePath: String = CLI.currentExecutablePath(),
                notifyDaemon: @escaping @Sendable (pid_t) -> Void = { kill($0, SIGHUP) }) {
        self.paths = paths
        self.environment = environment
        self.executablePath = executablePath
        self.notifyDaemon = notifyDaemon
    }

    public static func currentExecutablePath() -> String {
        URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    public static let usage = """
        wristmemo：把 iPhone 上 WristMemo 的文字记录同步到这台 Mac，并供 AI 助手查询。

        查询
          wristmemo status                          配对与同步时间、待转写段数、最新录音时间和文字覆盖日期
          wristmemo search <词…> [--from 日期] [--to 日期] [--kind 类型] [--limit 数量]
          wristmemo days [--from 日期] [--to 日期]   有哪些天
          wristmemo day <日期>                       某一天的概览：回顾、每小时摘要、场景、要点（日期写成 2026-11-09）
          wristmemo day <日期> --hour <小时>         某一小时的全部内容，含逐句转写（小时写成 09、15）
          wristmemo day <日期> --full | --json       整天的全文（很长，可能有几十万字）

        安装与配对
          wristmemo setup --library <文件夹> [--port 端口]
          wristmemo service install | uninstall | status
          wristmemo pair [--wait 秒数] [--reopen]     打开配对二维码页面并等待手机扫码（默认等 100 秒；
                                                     二维码还有效时再运行只是接着等，加 --reopen 才重新打开页面）
          wristmemo unpair <设备编号> | --all
          wristmemo doctor                           自检

          wristmemo serve                            后台接收服务（由系统自动启动，不用手动运行）
        """

    /// 运行一条命令，返回（退出码，输出文本）。
    public func run(_ raw: [String]) async -> (code: Int32, output: String) {
        guard let command = raw.first, command != "help", command != "--help" else { return (0, Self.usage) }
        let arguments = Arguments(Array(raw.dropFirst()))
        do {
            switch command {
            case "version": return (0, WristMemoVersion.current)
            case "setup": return (0, try encode(setup(arguments)))
            case "status": return (0, try encode(status()))
            case "search": return (0, try encode(search(arguments)))
            case "days": return (0, try encode(days(arguments)))
            case "day": return (0, try day(arguments))
            case "pair": return (0, try encode(await pair(arguments)))
            case "unpair": return (0, try encode(unpair(arguments)))
            case "service": return (0, try encode(service(arguments)))
            case "doctor": return (0, try encode(doctor()))
            default: throw CLIError("unknown_command", detail: "不认识的命令「\(command)」，运行 wristmemo help 查看用法。")
            }
        } catch let error as CLIError {
            return (1, (try? encode(ErrorOutput(error: error.code, hint: error.detail))) ?? error.code)
        } catch {
            return (1, (try? encode(ErrorOutput(error: "internal_error", hint: "\(error)"))) ?? "internal_error")
        }
    }

    struct ErrorOutput: Encodable {
        let error: String
        let hint: String
    }

    func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: - 安装

    struct SetupOutput: Encodable {
        let libraryPath: String
        let port: Int
        let warnings: [String]
        let hints: [String]
    }

    func setup(_ arguments: Arguments) throws -> SetupOutput {
        try paths.prepare()
        var config = Config.load(paths)
        let requested = arguments.options["library"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path }
        guard let libraryPath = requested ?? config?.libraryPath else {
            throw CLIError("library_required", detail: "第一次设置需要指定记录文件夹：wristmemo setup --library <文件夹>")
        }
        var port = config?.port ?? AppPaths.defaultPort
        if let text = arguments.options["port"] {
            guard let value = Int(text), (1024...65_535).contains(value) else {
                throw CLIError("bad_port", detail: "端口要在 1024 到 65535 之间。")
            }
            port = value
        }
        // 记录不能放在程序自己的目录里：卸载时那个目录会被清掉
        let home = paths.home.standardizedFileURL.path
        guard libraryPath != home, !libraryPath.hasPrefix(home + "/") else {
            throw CLIError("library_inside_home", detail: "记录文件夹不能放在 wristmemo 自己的目录（\(home)）里，请换一个位置。")
        }
        let library = LibraryStore(root: URL(fileURLWithPath: libraryPath, isDirectory: true))
        var warnings = HostAddresses.libraryWarnings(for: libraryPath)
        if library.hasForeignContent() { warnings.append("existing_folder") }
        do {
            try library.prepare()
        } catch {
            throw CLIError("library_unwritable", detail: "没法创建或写入「\(libraryPath)」，请换一个位置。")
        }
        let previousPath = config?.libraryPath
        if config == nil {
            config = Config(libraryPath: libraryPath, port: port)
        } else {
            config?.libraryPath = libraryPath
            config?.port = port
        }
        try config?.save(paths)
        // 换了文件夹：已配对的设备跟着换，否则它们还会往旧位置写
        if let previousPath, previousPath != libraryPath {
            var store = PairStore.load(paths)
            if store.pairs.contains(where: { $0.libraryPath == previousPath }) {
                store.pairs = store.pairs.map { pair in
                    var pair = pair
                    if pair.libraryPath == previousPath { pair.libraryPath = libraryPath }
                    return pair
                }
                try store.save(paths)
                warnings.append("library_moved")
            }
        }
        signalDaemon()
        return SetupOutput(libraryPath: libraryPath, port: port, warnings: warnings, hints: warnings.map(Self.warningHint))
    }

    static func warningHint(_ warning: String) -> String {
        switch warning {
        case "cloud_folder": "这个文件夹在云盘同步目录里，记录的文字会被云盘再上传到云端。请先向用户确认。"
        case "protected_folder": "这个位置受系统保护（文稿、桌面、下载），后台服务写入时系统会弹确认框，需要用户点「允许」。"
        case "existing_folder": "这个文件夹里已经有别的文件。WristMemo 会在里面新建 days/ 等子目录；已有的 README.md、AGENTS.md、index.md 会先备份到 conflicts/ 再替换。建议用一个专门的空文件夹，请先向用户确认。"
        case "library_moved": "记录文件夹换了位置。旧文件夹里已经同步的文件原样留着，不会自动搬过去；手机下次同步时会在新文件夹里重新落一份完整的（可以打开手机上的 WristMemo 点「立即同步」）。"
        default: warning
        }
    }

    /// 让后台服务重新读取配置和配对信息。
    func signalDaemon() {
        if let state = DaemonState.load(paths), state.isAlive { notifyDaemon(state.pid) }
    }

    // MARK: - 状态

    struct StatusOutput: Encodable {
        struct Service: Encodable {
            let running: Bool
            let listening: Bool
            let port: Int
            let error: String?
        }

        struct Library: Encodable {
            let path: String
            let exists: Bool
            let days: Int
            let firstDay: String?
            let lastDay: String?
            /// 最后一次有内容落盘的时间
            let lastChangeAt: String?
        }

        struct PhoneSnapshot: Encodable {
            let reported: Bool
            let reportedAt: String?
            let pendingCount: Int?
            let latestRecordingAt: String?
        }

        struct Device: Encodable {
            let pairID: String
            let name: String
            let pairedAt: Date
            /// 最后一次成功同步（包括「没有新内容」）的时间；后台服务重启后会清空
            let lastSyncAt: Date?
            let lastError: String?
            let library: Library
            let phoneStatus: PhoneSnapshot
        }

        let version: String
        let setUp: Bool
        let service: Service
        let devices: [Device]
        let pairing: String?
        let hints: [String]
    }

    private func deviceInfo(_ pair: PairRecord, state: DaemonState.PairState?) -> StatusOutput.Device {
        let path = pair.libraryPath
        let library = LibraryStore(root: URL(fileURLWithPath: path, isDirectory: true))
        let dates = LibraryReader(library: library).dates()
        let info = library.manifestInfo()
        // 解绑后原文件夹可能被另一台手机复用，不把上一台的快照当成新手机的状态。
        let status = info?.source.deviceID == pair.deviceID ? info?.phoneStatus : nil
        let snapshot = StatusOutput.PhoneSnapshot(
            reported: status != nil, reportedAt: status == nil ? nil : info?.phoneStatusAt,
            pendingCount: status?.pendingCount, latestRecordingAt: status?.latestRecordingAt
        )
        let contents = StatusOutput.Library(
            path: path, exists: FileManager.default.fileExists(atPath: path), days: dates.count, firstDay: dates.last, lastDay: dates.first,
            lastChangeAt: info?.fileCount == 0 ? nil : info?.updatedAt
        )
        return .init(pairID: pair.pairID, name: pair.deviceName, pairedAt: pair.pairedAt, lastSyncAt: state?.lastSyncAt,
                     lastError: state?.lastError, library: contents, phoneStatus: snapshot)
    }

    func status() -> StatusOutput {
        let config = Config.load(paths)
        let state = DaemonState.load(paths)
        let running = state?.isAlive ?? false
        let pairs = PairStore.load(paths).pairs
        var hints: [String] = []
        if config == nil { hints.append("还没设置：运行 wristmemo setup --library <文件夹>。") }
        if config != nil, !running { hints.append("后台接收服务没在运行：运行 wristmemo service install。") }
        if running, let error = state?.listenError, error != "not_set_up" {
            hints.append(error == "port_in_use" ? "端口被别的程序占用：用 wristmemo setup --port <别的端口> 换一个，然后重新配对。" : "监听出错：\(error)。")
        }
        if config != nil, pairs.isEmpty { hints.append("还没有配对手机：运行 wristmemo pair，然后在 iPhone 的「设置 → 同步到 Mac」里扫码。") }
        let pairing = running ? state?.pairing.flatMap { ["waiting", "paired"].contains($0.state) ? $0.state : nil } : nil
        return StatusOutput(
            version: WristMemoVersion.current, setUp: config != nil,
            service: .init(running: running, listening: running && (state?.listening ?? false), port: config?.port ?? 0,
                           error: running ? state?.listenError : nil),
            devices: pairs.map { deviceInfo($0, state: running ? state?.pairs[$0.pairID] : nil) },
            pairing: pairing, hints: hints
        )
    }

    // MARK: - 查询

    /// 查哪个文件夹：`--device` 指定设备（名字或编号），否则用最近有内容落盘的那台；还没配对时用设置里的文件夹。
    func library(_ arguments: Arguments) throws -> LibraryStore {
        let pairs = PairStore.load(paths).pairs
        let path: String?
        if let wanted = arguments.options["device"] {
            path = pairs.first { $0.pairID == wanted || $0.deviceName == wanted }?.libraryPath
            guard path != nil else { throw CLIError("unknown_device", detail: "没有叫「\(wanted)」的已配对设备，运行 wristmemo status 查看。") }
        } else {
            // 手机重装后会多出一条新的配对：默认读最近同步过的那台，不读旧的
            let newest = pairs.max { lhs, rhs in
                (lastChange(lhs.libraryPath) ?? .distantPast, lhs.pairedAt) < (lastChange(rhs.libraryPath) ?? .distantPast, rhs.pairedAt)
            }
            path = newest?.libraryPath ?? Config.load(paths)?.libraryPath
        }
        guard let path else { throw CLIError("not_set_up", detail: "还没设置：运行 wristmemo setup --library <文件夹>。") }
        return LibraryStore(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    private func lastChange(_ libraryPath: String) -> Date? {
        LibraryStore(root: URL(fileURLWithPath: libraryPath, isDirectory: true)).manifestInfo()
            .flatMap { $0.fileCount == 0 ? nil : ISO8601DateFormatter().date(from: $0.updatedAt) }
    }

    func dateOption(_ arguments: Arguments, _ name: String) throws -> String? {
        guard let value = arguments.options[name] else { return nil }
        guard LibraryReader.isDate(value) else { throw CLIError("bad_date", detail: "日期要写成 2026-11-09 这样。") }
        return value
    }

    struct SearchOutput: Encodable {
        let query: String
        let count: Int
        let lastChangeAt: String?
        let hits: [SearchHit]
    }

    func search(_ arguments: Arguments) throws -> SearchOutput {
        let query = arguments.positional.joined(separator: " ")
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw CLIError("query_required", detail: "用法：wristmemo search <词…> [--from 日期] [--to 日期] [--limit 数量]")
        }
        let library = try library(arguments)
        let limit = min(max(Int(arguments.options["limit"] ?? "") ?? 20, 1), 200)
        let kinds = (arguments.options["kind"] ?? "").split(separator: ",").map(String.init)
        do {
            let index = try SearchIndex(library: library)
            try index.refresh()
            let hits = try index.search(query, from: try dateOption(arguments, "from"), to: try dateOption(arguments, "to"),
                                        kinds: kinds, limit: limit)
            return SearchOutput(query: query, count: hits.count, lastChangeAt: library.manifestInfo()?.updatedAt, hits: hits)
        } catch let error as SearchIndexError {
            throw CLIError("search_failed", detail: error.description)
        }
    }

    struct DaysOutput: Encodable {
        let count: Int
        let days: [DayInfo]
    }

    func days(_ arguments: Arguments) throws -> DaysOutput {
        let days = LibraryReader(library: try library(arguments))
            .days(from: try dateOption(arguments, "from"), to: try dateOption(arguments, "to"))
        return DaysOutput(count: days.count, days: days)
    }

    func day(_ arguments: Arguments) throws -> String {
        guard let date = arguments.positional.first, LibraryReader.isDate(date) else {
            throw CLIError("bad_date", detail: "用法：wristmemo day 2026-11-09 [--hour 15] [--full] [--json]")
        }
        let reader = LibraryReader(library: try library(arguments))
        if arguments.flags.contains("full") {
            guard let markdown = reader.markdown(date) else { throw CLIError("no_such_day", detail: "没有 \(date) 的记录。") }
            return markdown
        }
        guard var document = reader.document(date) else { throw CLIError("no_such_day", detail: "没有 \(date) 的记录。") }
        if let hour = arguments.options["hour"] {
            guard let value = Int(hour), (0...23).contains(value) else {
                throw CLIError("bad_hour", detail: "小时要写成 0 到 23 的数字，例如 --hour 15。")
            }
            let label = String(format: "%02d", value)
            if arguments.flags.contains("json") {
                document.hours = document.hours.filter { $0.label.hasPrefix(label) }
                guard !document.hours.isEmpty else { throw CLIError("no_such_hour", detail: "\(date) \(label) 点没有记录。") }
                return String(decoding: try document.encoded(), as: UTF8.self)
            }
            guard let detail = LibraryReader.hourDetail(document, hour: label) else {
                throw CLIError("no_such_hour", detail: "\(date) \(label) 点没有记录。运行 wristmemo day \(date) 看这一天有哪些小时。")
            }
            return detail
        }
        if arguments.flags.contains("json") { return String(decoding: try document.encoded(), as: UTF8.self) }
        return LibraryReader.overview(document)
    }

    // MARK: - 配对

    struct PairOutput: Encodable {
        /// waiting（还在等扫码，可以再运行一次继续等）、paired（已配对，首次同步进行中）、done（首次同步完成）、
        /// sync_failed（已配对，但首次同步没传完）、expired
        let state: String
        let deviceName: String?
        let receivedFiles: Int
        let totalFiles: Int
        let secondsLeft: Int
        /// 只有加了 --no-open 才给出页面地址；默认直接在浏览器里打开，不经过输出
        let pageURL: String?
        let hint: String
    }

    func pair(_ arguments: Arguments) async throws -> PairOutput {
        guard let config = Config.load(paths) else {
            throw CLIError("not_set_up", detail: "还没设置：先运行 wristmemo setup --library <文件夹>。")
        }
        guard let running = DaemonState.load(paths), running.isAlive else {
            throw CLIError("service_not_running", detail: "后台接收服务没在运行：先运行 wristmemo service install。")
        }
        // 已经有一份还没过期的配对信息就接着用，不重新生成二维码
        var pending = PendingPairing.load(paths).flatMap { $0.isValid() ? $0 : nil }
        let isNew = pending == nil
        if pending == nil {
            let addresses = HostAddresses.candidates()
            guard !addresses.hosts.isEmpty else {
                throw CLIError("no_network", detail: "这台 Mac 现在没有连局域网，连上 Wi-Fi 或网线后再试。")
            }
            let created = PendingPairing.make(macID: config.macID, hosts: addresses.hosts, ipv4: addresses.primaryIPv4, port: config.port)
            try created.save(paths)
            pending = created
            notifyDaemon(running.pid)
        }
        guard let pending else { throw CLIError("internal_error", detail: "配对信息生成失败。") }

        // 等后台服务把配对页面开起来
        var pagePort: Int?
        for _ in 0..<50 {
            if let pairing = DaemonState.load(paths)?.pairing, let port = pairing.pagePort, pairing.id == pending.id {
                pagePort = port
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let pagePort else {
            throw CLIError("pairing_page_failed", detail: "后台服务没有打开配对页面，运行 wristmemo doctor 看看原因。")
        }
        let url = "http://127.0.0.1:\(pagePort)/\(pending.token)/"
        let showURL = arguments.flags.contains("no-open")
        // 接着等上一次的二维码时不重复开页面，除非明确要求
        if !showURL, isNew || arguments.flags.contains("reopen") {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [url]
            try? open.run()
            open.waitUntilExit()
        }

        let wait = min(max(Double(arguments.options["wait"] ?? "") ?? 100, 0), 600)
        let deadline = Date().addingTimeInterval(wait)
        // 只认属于这次配对的状态，避免读到上一次配对留下的结果
        func current() -> DaemonState.Pairing? {
            DaemonState.load(paths)?.pairing.flatMap { $0.id == pending.id ? $0 : nil }
        }
        var pairing = current()
        while Date() < deadline {
            pairing = current()
            if let state = pairing?.state, ["done", "expired", "sync_failed"].contains(state) { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let state = pairing?.state ?? "waiting"
        let hint: String
        switch state {
        case "done": hint = "配对和第一次同步都完成了。运行 wristmemo status 查看覆盖了哪些天。"
        case "paired": hint = "已配对，第一次同步还在进行。稍后运行 wristmemo status 查看。"
        case "sync_failed": hint = "已经配对成功，但第一次同步没有传完。请用户打开手机上的 WristMemo（会自动接着传），然后运行 wristmemo status 查看。不用重新配对。"
        case "expired": hint = "二维码过期了。再运行一次 wristmemo pair 生成新的。"
        default: hint = "配对页面已在浏览器里打开，等用户用 iPhone 的「设置 → 同步到 Mac → 扫一扫」扫码。再运行一次 wristmemo pair --wait 100 可以接着等（二维码不变，也不会再开一个页面；用户把页面关掉了就加 --reopen）。"
        }
        return PairOutput(
            state: state, deviceName: pairing?.deviceName, receivedFiles: pairing?.receivedFiles ?? 0, totalFiles: pairing?.totalFiles ?? 0,
            secondsLeft: max(0, Int(pending.expiresAt.timeIntervalSinceNow)), pageURL: showURL ? url : nil, hint: hint
        )
    }

    struct UnpairOutput: Encodable {
        let removed: [String]
        let hint: String
    }

    func unpair(_ arguments: Arguments) throws -> UnpairOutput {
        var store = PairStore.load(paths)
        let removed: [PairRecord]
        if arguments.flags.contains("all") {
            removed = store.pairs
        } else if let wanted = arguments.positional.first {
            removed = store.pairs.filter { $0.pairID == wanted || $0.deviceName == wanted }
        } else {
            throw CLIError("device_required", detail: "用法：wristmemo unpair <设备编号或名字>，或 wristmemo unpair --all")
        }
        guard !removed.isEmpty else { throw CLIError("unknown_device", detail: "没有找到要解绑的设备，运行 wristmemo status 查看。") }
        store.pairs.removeAll { record in removed.contains { $0.pairID == record.pairID } }
        try store.save(paths)
        signalDaemon()
        return UnpairOutput(removed: removed.map(\.deviceName), hint: "已解绑，这些设备不能再往这台 Mac 推送。已经同步下来的记录文件夹原样保留。")
    }

    // MARK: - 后台服务

    struct ServiceOutput: Encodable {
        let label: String
        let installed: Bool
        let loaded: Bool
        let running: Bool
        let plist: String
    }

    func service(_ arguments: Arguments) throws -> ServiceOutput {
        let label = LaunchAgent.label(environment: environment)
        switch arguments.positional.first {
        case "install":
            guard Config.load(paths) != nil else {
                throw CLIError("not_set_up", detail: "先运行 wristmemo setup --library <文件夹>，再登记后台服务。")
            }
            try LaunchAgent.install(label: label, binary: executablePath, paths: paths, customHome: environment["WRISTMEMO_HOME"]?.isEmpty == false)
            // 等它起来并写出状态
            for _ in 0..<50 where DaemonState.load(paths)?.isAlive != true { Thread.sleep(forTimeInterval: 0.1) }
        case "uninstall":
            LaunchAgent.uninstall(label: label)
        case "status", nil:
            break
        default:
            throw CLIError("unknown_command", detail: "用法：wristmemo service install | uninstall | status")
        }
        return ServiceOutput(
            label: label, installed: FileManager.default.fileExists(atPath: LaunchAgent.plistURL(label: label).path),
            loaded: LaunchAgent.isLoaded(label: label), running: DaemonState.load(paths)?.isAlive ?? false,
            plist: LaunchAgent.plistURL(label: label).path
        )
    }

    // MARK: - 自检

    struct DoctorOutput: Encodable {
        struct Check: Encodable {
            let name: String
            let ok: Bool
            let detail: String
        }

        let ok: Bool
        let checks: [Check]
    }

    func doctor() -> DoctorOutput {
        var checks: [DoctorOutput.Check] = []
        let config = Config.load(paths)
        checks.append(.init(name: "设置", ok: config != nil, detail: config.map { "记录文件夹：\($0.libraryPath)，端口：\($0.port)" } ?? "还没运行 wristmemo setup"))
        if let config {
            let writable = FileManager.default.isWritableFile(atPath: config.libraryPath)
            checks.append(.init(name: "记录文件夹可写", ok: writable, detail: writable ? "可以写入" : "不存在或没有写入权限"))
            for warning in HostAddresses.libraryWarnings(for: config.libraryPath) {
                checks.append(.init(name: "记录文件夹位置", ok: false, detail: Self.warningHint(warning)))
            }
        }
        let state = DaemonState.load(paths)
        let running = state?.isAlive ?? false
        checks.append(.init(name: "后台接收服务", ok: running, detail: running ? "运行中（进程 \(state?.pid ?? 0)）" : "没在运行"))
        let pairs = PairStore.load(paths).pairs
        if running {
            let listening = state?.listening ?? false
            let idle = pairs.isEmpty && state?.pairing?.state != "waiting"
            checks.append(.init(
                name: "监听端口", ok: listening || idle,
                detail: listening ? "正在监听 \(state?.port ?? 0)" : idle ? "还没有配对设备，暂不开端口" : "没在监听：\(state?.listenError ?? "原因未知")"
            ))
        }
        checks.append(.init(name: "已配对设备", ok: !pairs.isEmpty, detail: pairs.isEmpty ? "还没有" : pairs.map(\.deviceName).joined(separator: "、")))
        let addresses = HostAddresses.candidates()
        checks.append(.init(name: "局域网地址", ok: !addresses.hosts.isEmpty, detail: addresses.hosts.isEmpty ? "没有连局域网" : addresses.hosts.joined(separator: "、")))
        checks.append(.init(name: "系统防火墙", ok: true, detail: Self.firewallDetail()))
        return DoctorOutput(ok: checks.allSatisfy(\.ok), checks: checks)
    }

    /// 防火墙打开时，系统会问一次是否允许 wristmemo 接受传入连接，需要用户点「允许」。
    static func firewallDetail() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")
        process.arguments = ["--getglobalstate"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return "状态未知" }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if output.contains("enabled") || output.contains("State = 1") || output.contains("State = 2") {
            return "已打开：系统会弹一次「是否允许 wristmemo 接受传入网络连接」，请点「允许」；每次升级后可能再问一次"
        }
        return output.contains("disabled") || output.contains("State = 0") ? "未打开，不影响" : "状态未知"
    }
}
