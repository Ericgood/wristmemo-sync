import Foundation
import Network
import SyncKit
@testable import WristMemoMac

final class TemporaryDirectory: @unchecked Sendable {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("wristmemo-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// 一份合成的一天记录。
func sampleDay(_ date: String, review: String? = "今天主要在赶发布。", sentences: [(String, String)]) -> DayDocument {
    DayDocument(
        date: date, timeZone: "Asia/Shanghai",
        review: review.map { .init(text: $0, createdAt: "\(date)T22:00:00+08:00") },
        hours: [.init(
            start: "\(date)T09:00:00+08:00", label: "09:00", summary: "上午和同事讨论了发布安排",
            highlights: [.init(time: "09:12", text: "定在周五交付")],
            scenes: [.init(from: "09:00", to: "09:40", kind: "meeting", source: "me", text: "排期会", people: "小王")],
            marks: [], context: nil,
            segments: [.init(id: "S-\(date)", start: "\(date)T09:00:12+08:00", duration: 300, source: "watch", locale: "zh-CN",
                             audioOnPhone: true, pieces: sentences.map { .init(at: $0.0, text: $0.1, confidence: 0.9) })]
        )]
    )
}

/// 手机端要推的内容：若干天的 Markdown 和 JSON。
struct DaysSource: SyncSource {
    let contents: [String: Data]

    var phoneStatus: PhoneStatus?

    init(_ days: [DayDocument]) throws {
        var contents: [String: Data] = [:]
        for day in days {
            contents[SyncPath.day(day.date, extension: "json")] = try day.encoded()
            contents[SyncPath.day(day.date, extension: "md")] = Data("# \(day.date)\n\n\(day.review?.text ?? "")\n".utf8)
        }
        self.contents = contents
    }

    func manifest() async throws -> SyncManifest {
        SyncManifest(files: contents.map { SyncFile(path: $0.key, sha256: SyncCrypto.sha256Hex($0.value), size: $0.value.count) }, phoneStatus: phoneStatus)
    }

    func data(for file: SyncFile) async throws -> Data {
        guard let data = contents[file.path] else { throw SyncError.missingFile }
        return data
    }
}

/// 直接往文件夹里放一批记录（不经过网络），给查询类测试用。
func fill(_ library: LibraryStore, with days: [DayDocument]) async throws {
    let source = try DaysSource(days)
    let manifest = try await source.manifest()
    for file in manifest.files where library.missing(from: manifest).contains(file.path) {
        let writer = try library.stagingWriter(for: file)
        try writer.append(source.contents[file.path] ?? Data())
        try writer.finish()
    }
    try library.commit(manifest, source: LibrarySource(deviceName: "测试 iPhone", deviceID: "phone-1"))
}

/// 找一个当前空闲的端口。
func freePort() async throws -> Int {
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let listener = try NWListener(using: parameters, on: .any)
    // 不设连接处理回调的监听端启动时会直接报错
    listener.newConnectionHandler = { $0.cancel() }
    defer { listener.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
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
        listener.start(queue: DispatchQueue(label: "test.freeport"))
    }
}

/// 等某个条件成立，最多等几秒。
func waitUntil(seconds: Double = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return await condition()
}
