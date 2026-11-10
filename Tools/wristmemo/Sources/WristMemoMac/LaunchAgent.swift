import Foundation

/// 把后台接收服务登记成登录后自动启动（用户级 LaunchAgent）。
public enum LaunchAgent {
    public static func label(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let custom = environment["WRISTMEMO_LABEL"] ?? ""
        let allowed = custom.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        return custom.isEmpty || !allowed ? AppPaths.defaultLabel : custom
    }

    public static func plistURL(label: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// 登记文件的内容。只有在用了非默认目录时才把目录写进环境变量。
    public static func plist(label: String, binary: String, paths: AppPaths, customHome: Bool) throws -> Data {
        var dictionary: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary, "serve"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "ProcessType": "Background",
            "StandardOutPath": paths.serveLog.path,
            "StandardErrorPath": paths.serveLog.path,
        ]
        if customHome { dictionary["EnvironmentVariables"] = ["WRISTMEMO_HOME": paths.home.path] }
        return try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    }

    private static var domain: String { "gui/\(getuid())" }

    public static func isLoaded(label: String) -> Bool {
        run(["print", "\(domain)/\(label)"]).status == 0
    }

    public static func install(label: String, binary: String, paths: AppPaths, customHome: Bool) throws {
        try paths.prepare()
        let url = plistURL(label: label)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isLoaded(label: label) { _ = run(["bootout", "\(domain)/\(label)"]) }
        try plist(label: label, binary: binary, paths: paths, customHome: customHome).write(to: url, options: .atomic)
        // 刚卸掉的服务可能还没完全退出，登记失败时稍等再试
        var result = run(["bootstrap", domain, url.path])
        for _ in 0..<5 where result.status != 0 {
            Thread.sleep(forTimeInterval: 1)
            result = run(["bootstrap", domain, url.path])
        }
        guard result.status == 0 else { throw CLIError("service_install_failed", detail: result.output) }
    }

    public static func uninstall(label: String) {
        if isLoaded(label: label) { _ = run(["bootout", "\(domain)/\(label)"]) }
        try? FileManager.default.removeItem(at: plistURL(label: label))
    }

    private static func run(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "launchctl 无法运行")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data.prefix(500), as: UTF8.self))
    }
}

/// 命令行的出错信息：`code` 给程序和 AI 助手判断，`detail` 给人看。
public struct CLIError: Error, Equatable {
    public let code: String
    public let detail: String

    public init(_ code: String, detail: String) {
        self.code = code
        self.detail = detail
    }
}
