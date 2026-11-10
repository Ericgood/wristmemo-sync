import Foundation
import Testing
@testable import SyncKit

struct CryptoTests {
    @Test func proofVerifiesOnlyWithSameKeyNonceAndPair() {
        let key = SyncCrypto.randomBytes(32), nonce = SyncCrypto.randomBytes(32)
        let proof = SyncCrypto.proof(key: key, nonce: nonce, pairID: "aabbccddeeff0011")
        #expect(SyncCrypto.isValidProof(proof, key: key, nonce: nonce, pairID: "aabbccddeeff0011"))
        #expect(!SyncCrypto.isValidProof(proof, key: SyncCrypto.randomBytes(32), nonce: nonce, pairID: "aabbccddeeff0011"))
        #expect(!SyncCrypto.isValidProof(proof, key: key, nonce: SyncCrypto.randomBytes(32), pairID: "aabbccddeeff0011"))
        #expect(!SyncCrypto.isValidProof(proof, key: key, nonce: nonce, pairID: "0000000000000000"))
    }

    @Test func tlsKeyIsDerivedNotTheRawKey() {
        let key = Data(repeating: 7, count: 32)
        #expect(SyncCrypto.tlsKey(from: key) == SyncCrypto.tlsKey(from: key))
        #expect(SyncCrypto.tlsKey(from: key) != key)
        #expect(SyncCrypto.tlsKey(from: key).count == 32)
    }

    @Test func sha256MatchesKnownVector() {
        #expect(SyncCrypto.sha256Hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        var streaming = StreamingSHA256()
        streaming.update(Data("a".utf8))
        streaming.update(Data("bc".utf8))
        #expect(streaming.finalizeHex() == SyncCrypto.sha256Hex(Data("abc".utf8)))
    }
}

struct PairingOfferTests {
    @Test func qrTextRoundTrips() throws {
        let offer = PairingOffer.make(macID: "mac-1", hosts: ["erics-mac.local", "192.168.1.5"], port: 47_321)
        let text = try offer.qrText()
        #expect(text.hasPrefix("WM1."))
        #expect(try PairingOffer.parse(qr: " " + text + "\n") == offer)
        #expect(offer.key.count == 32)
        #expect(offer.pairID.count == 16)
    }

    @Test func eachOfferHasItsOwnKey() {
        let first = PairingOffer.make(macID: "m", hosts: ["a.local"], port: 1)
        let second = PairingOffer.make(macID: "m", hosts: ["a.local"], port: 1)
        #expect(first.key != second.key)
        #expect(first.pairID != second.pairID)
    }

    @Test func rejectsForeignAndBrokenCodes() {
        #expect(throws: PairingError.notWristMemoCode) { try PairingOffer.parse(qr: "https://example.com") }
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(qr: "WM1.not-base64!!") }
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(qr: "WM1." + Base64URL.encode(Data("{}".utf8))) }
    }

    @Test func rejectsWrongVersionAndBadFields() throws {
        let future = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), macID: "m", hosts: ["a.local"], port: 80, version: 9)
        #expect(throws: PairingError.unsupportedVersion(9)) { try PairingOffer.parse(qr: try future.qrText()) }
        let shortKey = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 8), macID: "m", hosts: ["a.local"], port: 80)
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(qr: try shortKey.qrText()) }
        let noHost = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), macID: "m", hosts: [], port: 80)
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(qr: try noHost.qrText()) }
        let badPort = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), macID: "m", hosts: ["a"], port: 70_000)
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(qr: try badPort.qrText()) }
    }

    @Test func manualCodeCarriesAddressAndDerivesTheSameOfferOnBothSides() throws {
        let secret = Data((1...10).map { UInt8($0) })
        let code = try #require(PairingOffer.manualCode(ipv4: [192, 168, 1, 5], port: 47_321, secret: secret))
        #expect(code.filter { $0 != "-" }.count == 26)
        #expect(code.split(separator: "-").count == 6)

        let parsed = try PairingOffer.parse(manualCode: code.lowercased().replacingOccurrences(of: "-", with: " "))
        let macSide = PairingOffer.manualOffer(secret: secret, hosts: ["192.168.1.5"], port: 47_321, macID: "")
        #expect(parsed == macSide)
        #expect(parsed.hosts == ["192.168.1.5"])
        #expect(parsed.port == 47_321)
        #expect(parsed.key.count == 32)
    }

    @Test func manualCodeRejectsBadInput() {
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(manualCode: "ABCDE") }
        // 0、1、I、O 不在字符表里
        #expect(throws: PairingError.malformed) { try PairingOffer.parse(manualCode: String(repeating: "0", count: 26)) }
        #expect(PairingOffer.manualCode(ipv4: [1, 2, 3], port: 80, secret: Data(count: 10)) == nil)
        #expect(PairingOffer.manualCode(ipv4: [1, 2, 3, 4], port: 80, secret: Data(count: 3)) == nil)
    }
}

struct SyncHostTests {
    @Test(arguments: [
        "192.168.1.5", "10.0.0.8", "172.16.0.1", "172.31.255.254", "169.254.3.4", "127.0.0.1", "erics-macbook-pro.local", "Mac-mini.LOCAL",
        "fe80::1c2a:3b4c:5d6e:7f80", "fe80::1%en0", "fd12:3456:789a::1", "::1",
    ])
    func acceptsLocalNetworkAddresses(host: String) {
        #expect(SyncHost.isLocal(host))
    }

    @Test(arguments: [
        "8.8.8.8", "172.32.0.1", "172.15.0.1", "192.169.1.1", "100.64.0.1", "evil.example.com", "example.com", "local", ".local",
        "evil.com.local.attacker.net", "a b.local", "2001:4860:4860::8888", "", "192.168.1", "192.168.1.256", "192.168.1.5.evil.com",
        "1.2.3.4.local/../x", "198.18.0.1",
    ])
    func rejectsEverythingElse(host: String) {
        #expect(!SyncHost.isLocal(host))
    }

    @Test func pairingCodesPointingOutsideTheLocalNetworkAreRejected() throws {
        let internet = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), macID: "m", hosts: ["a.local", "8.8.8.8"], port: 80)
        #expect(throws: PairingError.notLocal) { try PairingOffer.parse(qr: try internet.qrText()) }
        let domain = PairingOffer(pairID: "aabbccddeeff0011", key: Data(repeating: 1, count: 32), macID: "m", hosts: ["attacker.example.com"], port: 80)
        #expect(throws: PairingError.notLocal) { try PairingOffer.parse(qr: try domain.qrText()) }
        let publicCode = try #require(PairingOffer.manualCode(ipv4: [8, 8, 8, 8], port: 443, secret: Data(count: 10)))
        #expect(throws: PairingError.notLocal) { try PairingOffer.parse(manualCode: publicCode) }
    }
}

struct FrameTests {
    @Test func framesSurviveArbitrarySplitting() throws {
        let frames: [SyncFrame] = [.message(Data(#"{"op":"bye"}"#.utf8)), .chunk(Data(repeating: 9, count: 5_000)), .chunk(Data()), .message(Data("{}".utf8))]
        let bytes = frames.reduce(Data()) { $0 + $1.encoded() }
        for step in [1, 3, 7, 4_096, bytes.count] {
            var decoder = SyncFrameDecoder()
            var decoded: [SyncFrame] = []
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + step, bytes.count)
                decoder.append(bytes.subdata(in: offset..<end))
                while let frame = try decoder.next() { decoded.append(frame) }
                offset = end
            }
            #expect(decoded == frames)
        }
    }

    @Test func rejectsUnknownTypeAndOversizedFrames() {
        var unknown = SyncFrameDecoder()
        unknown.append(Data([9, 0, 0, 0, 1, 0]))
        #expect(throws: SyncFrameError.unknownType(9)) { try unknown.next() }

        var huge = SyncFrameDecoder()
        huge.append(Data([2, 0x7f, 0xff, 0xff, 0xff]))
        #expect(throws: SyncFrameError.tooLarge(0x7fff_ffff)) { try huge.next() }
    }

    @Test func messageRoundTrips() throws {
        var message = SyncMessage(.put)
        message.path = dayOne
        message.sha256 = String(repeating: "a", count: 64)
        message.size = 12
        message.nonce = Data([1, 2, 3])
        #expect(try SyncMessage.decode(try message.encoded()) == message)
    }
}

struct ManifestTests {
    @Test func headDependsOnContentNotOrder() {
        let a = SyncFile(path: dayOne, sha256: String(repeating: "a", count: 64), size: 1)
        let b = SyncFile(path: dayTwo, sha256: String(repeating: "b", count: 64), size: 2)
        #expect(SyncManifest(files: [a, b]).head == SyncManifest(files: [b, a]).head)
        #expect(SyncManifest(files: [a, b]).head != SyncManifest(files: [a]).head)
        let changed = SyncFile(path: dayTwo, sha256: String(repeating: "c", count: 64), size: 2)
        #expect(SyncManifest(files: [a, b]).head != SyncManifest(files: [a, changed]).head)
        #expect(SyncManifest(files: [a, b]).totalSize == 3)
    }

    @Test(arguments: [
        "days/2026/11/2026-11-09.md", "days/2026/11/2026-11-09.json", "talk/2026/2026-11.md", "chat/history.json",
    ])
    func allowsPhoneOwnedPaths(path: String) {
        #expect(SyncPath.isAllowed(path))
    }

    @Test(arguments: [
        "../etc/passwd", "days/../../x.md", "/etc/passwd", "days/2026/11/x.sh", "notes/mine.md", "manifest.json",
        "README.md", "days/.hidden.md", "days//x.md", "days/x", "days\\x.md", "days/名字.md", "days/a b.md",
        "archive/x.md", ".wristmemo/staging/x.md", "days/a/b/c/d/e/f.md", "days/.md",
    ])
    func rejectsEverythingElse(path: String) {
        #expect(!SyncPath.isAllowed(path))
    }

    @Test func validateCatchesDuplicatesAndBadHashes() {
        let good = SyncFile(path: dayOne, sha256: String(repeating: "a", count: 64), size: 1)
        #expect(throws: Never.self) { try SyncManifest(files: [good]).validate() }
        #expect(throws: SyncError.invalidManifest) { try SyncManifest(files: [good, good]).validate() }
        #expect(throws: SyncError.invalidManifest) {
            try SyncManifest(files: [SyncFile(path: dayOne, sha256: "abc", size: 1)]).validate()
        }
        #expect(throws: SyncError.invalidManifest) {
            try SyncManifest(files: [SyncFile(path: dayOne, sha256: String(repeating: "A", count: 64), size: 1)]).validate()
        }
        #expect(throws: SyncError.invalidManifest) {
            try SyncManifest(files: [SyncFile(path: dayOne, sha256: String(repeating: "a", count: 64), size: -1)]).validate()
        }
        #expect(throws: SyncError.invalidPath) {
            try SyncManifest(files: [SyncFile(path: "../x.md", sha256: String(repeating: "a", count: 64), size: 1)]).validate()
        }
    }

    @Test func dayPathUsesYearAndMonthFolders() {
        #expect(SyncPath.day("2026-11-09", extension: "md") == "days/2026/11/2026-11-09.md")
        #expect(SyncPath.isAllowed(SyncPath.day("2026-11-09", extension: "json")))
    }
}

struct DayDocumentTests {
    @Test func encodingIsStableAndRoundTrips() throws {
        let document = DayDocument(
            date: "2026-11-09", timeZone: "America/Los_Angeles",
            review: .init(text: "今天开了会", createdAt: "2026-11-09T22:00:00-08:00"),
            hours: [.init(start: "2026-11-09T09:00:00-08:00", label: "09:00", summary: "讨论排期", highlights: [.init(time: "09:12", text: "周五交付")],
                          scenes: [.init(from: "09:00", to: "09:40", kind: "meeting", source: "me", text: "排期会", people: nil)],
                          marks: [], context: nil,
                          segments: [.init(id: "S1", start: "2026-11-09T09:00:12-08:00", duration: 300, source: "watch", locale: "zh-CN",
                                           audioOnPhone: true, pieces: [.init(at: "09:00:15", text: "先看排期", confidence: 0.91)])])]
        )
        let first = try document.encoded(), second = try document.encoded()
        #expect(first == second)
        #expect(try DayDocument.decode(first) == document)
        #expect(String(decoding: first, as: UTF8.self).contains("https://") == false)
        #expect(first.last == 0x0a)
    }
}
