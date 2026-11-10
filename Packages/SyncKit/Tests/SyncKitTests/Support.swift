import Foundation
@testable import SyncKit

/// 每个测试一个临时文件夹，结束时删掉。
final class TemporaryDirectory: @unchecked Sendable {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("synckit-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// 内存里的一份「手机上的文件」。
struct MemorySource: SyncSource {
    let contents: [String: Data]

    init(_ texts: [String: String]) {
        contents = texts.mapValues { Data($0.utf8) }
    }

    var syncManifest: SyncManifest {
        SyncManifest(files: contents.map { SyncFile(path: $0.key, sha256: SyncCrypto.sha256Hex($0.value), size: $0.value.count) })
    }

    func manifest() async throws -> SyncManifest { syncManifest }

    func data(for file: SyncFile) async throws -> Data {
        guard let data = contents[file.path] else { throw SyncError.missingFile }
        return data
    }
}

/// 测试用的 Mac 端：密钥和待配对信息都放在内存里。
actor TestHost: SyncServerDelegate {
    private(set) var keys: [String: Data] = [:]
    private(set) var offers: [String: PairingOffer] = [:]
    private(set) var pairedNames: [String: String] = [:]
    let libraryRoot: URL
    let info = SyncHostInfo(name: "测试 Mac", deviceID: "mac-1", hosts: ["test.local", "192.168.1.5"], port: 47_321)

    init(libraryRoot: URL) {
        self.libraryRoot = libraryRoot
    }

    func add(key: Data, pairID: String) { keys[pairID] = key }
    func add(offer: PairingOffer) { offers[offer.pairID] = offer }

    func key(forPair pairID: String) async -> Data? { keys[pairID] }
    func pendingOffer(forPair pairID: String) async -> PairingOffer? { offers[pairID] }

    func completePairing(offer: PairingOffer, newKey: Data, deviceName: String, deviceID: String) async throws {
        offers[offer.pairID] = nil
        keys[offer.pairID] = newKey
        pairedNames[offer.pairID] = deviceName
    }

    func hostInfo() async -> SyncHostInfo { info }
    func library(forPair pairID: String) async throws -> LibraryStore { LibraryStore(root: libraryRoot) }
    func source(forPair pairID: String) async -> LibrarySource { LibrarySource(deviceName: pairedNames[pairID] ?? "iPhone", deviceID: "phone-1") }
    func progress(pairID: String, receivedFiles: Int, totalFiles: Int) async {}
}

func text(at url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
}

let dayOne = "days/2026/11/2026-11-08.md"
let dayOneJSON = "days/2026/11/2026-11-08.json"
let dayTwo = "days/2026/11/2026-11-09.md"
