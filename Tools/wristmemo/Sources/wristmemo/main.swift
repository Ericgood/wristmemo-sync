import Foundation
import WristMemoMac

let arguments = Array(CommandLine.arguments.dropFirst())
let paths = AppPaths.resolve()

if arguments.first == "serve" {
    // 后台接收服务：一直运行，直到系统让它退出
    try? paths.prepare()
    // 日志只有事件和计数，没有记录内容；太大了就清空重来
    if let size = try? FileManager.default.attributesOfItem(atPath: paths.serveLog.path)[.size] as? Int, size > 1_000_000 {
        try? Data().write(to: paths.serveLog)
    }
    let daemon = SyncDaemon(paths: paths) { line in
        FileHandle.standardError.write(Data("\(Date().ISO8601Format()) \(line)\n".utf8))
    }
    signal(SIGHUP, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let reload = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    reload.setEventHandler { Task { await daemon.reload() } }
    reload.resume()
    let sources = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            Task {
                await daemon.stop()
                exit(0)
            }
        }
        source.resume()
        return source
    }
    _ = sources
    Task { await daemon.start() }
    dispatchMain()
}

let result = await CLI(paths: paths).run(arguments)
print(result.output)
exit(result.code)
