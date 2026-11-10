import Foundation

public enum PairingError: Error, Equatable, Sendable {
    case notWristMemoCode
    case malformed
    case unsupportedVersion(Int)
    /// 配对码里的地址不在局域网里
    case notLocal
}

/// 配对时 Mac 给手机的一次性信息：去哪连、用哪把一次性密钥。
/// 二维码里放完整信息；扫不了时用手动码（只含一个 IPv4 地址、端口和 80 比特的种子）。
public struct PairingOffer: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    static let qrPrefix = "WM1."
    static let manualSecretLength = 10
    /// 去掉了 0、1、I、O，手抄时不容易看错。
    static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    public let version: Int
    /// 这次配对的编号，也是以后这对设备的身份名（16 位十六进制）。
    public let pairID: String
    /// 一次性密钥：只在配对那一次连接里用，配对成功后换成手机生成的长期密钥。
    public let key: Data
    public let macID: String
    /// 手机依次尝试的地址：`.local` 主机名和局域网 IP。
    public let hosts: [String]
    public let port: Int

    private enum CodingKeys: String, CodingKey {
        case version = "v", pairID = "i", key = "k", macID = "m", hosts = "h", port = "p"
    }

    public init(pairID: String, key: Data, macID: String, hosts: [String], port: Int, version: Int = PairingOffer.currentVersion) {
        self.version = version
        self.pairID = pairID
        self.key = key
        self.macID = macID
        self.hosts = hosts
        self.port = port
    }

    /// 生成一份新的二维码配对信息（256 比特的一次性密钥）。
    public static func make(macID: String, hosts: [String], port: Int) -> PairingOffer {
        PairingOffer(
            pairID: SyncCrypto.hex(SyncCrypto.randomBytes(8)),
            key: SyncCrypto.randomBytes(SyncCrypto.keyLength),
            macID: macID, hosts: hosts, port: port
        )
    }

    // MARK: - 二维码

    public func qrText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.qrPrefix + Base64URL.encode(try encoder.encode(self))
    }

    public static func parse(qr text: String) throws -> PairingOffer {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(qrPrefix) else { throw PairingError.notWristMemoCode }
        guard let data = Base64URL.decode(String(trimmed.dropFirst(qrPrefix.count))),
              let offer = try? JSONDecoder().decode(PairingOffer.self, from: data)
        else { throw PairingError.malformed }
        try offer.validate()
        return offer
    }

    func validate() throws {
        guard version == Self.currentVersion else { throw PairingError.unsupportedVersion(version) }
        guard key.count == SyncCrypto.keyLength,
              pairID.count == 16, pairID.allSatisfy(\.isHexDigit),
              !hosts.isEmpty, hosts.count <= 8, hosts.allSatisfy({ !$0.isEmpty && $0.count <= 255 }),
              (1...65_535).contains(port), macID.count <= 64
        else { throw PairingError.malformed }
        // 伪造的配对码可能把手机引到公网上的主机：只认局域网地址
        guard hosts.allSatisfy(SyncHost.isLocal) else { throw PairingError.notLocal }
    }

    // MARK: - 手动码

    /// 手动码：IPv4（4 字节）+ 端口（2 字节）+ 种子（10 字节），按 5 比特一个字符编码成 26 个字符，每 5 个一组。
    public static func manualCode(ipv4: [UInt8], port: Int, secret: Data) -> String? {
        guard ipv4.count == 4, (1...65_535).contains(port), secret.count == manualSecretLength else { return nil }
        let bytes = ipv4 + [UInt8(port >> 8), UInt8(port & 0xff)] + Array(secret)
        var bits = 0, value = 0
        var characters: [Character] = []
        for byte in bytes {
            value = (value << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                characters.append(alphabet[(value >> bits) & 31])
            }
        }
        if bits > 0 { characters.append(alphabet[(value << (5 - bits)) & 31]) }
        return stride(from: 0, to: characters.count, by: 5)
            .map { String(characters[$0..<min($0 + 5, characters.count)]) }
            .joined(separator: "-")
    }

    /// 由手动码还原配对信息。种子同时派生出配对编号和一次性密钥，Mac 端用同样的算法，所以两边对得上。
    public static func parse(manualCode text: String) throws -> PairingOffer {
        let characters = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard characters.count == 26 else { throw PairingError.malformed }
        var bits = 0, value = 0
        var bytes: [UInt8] = []
        for character in characters {
            guard let index = alphabet.firstIndex(of: character) else { throw PairingError.malformed }
            value = (value << 5) | index
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((value >> bits) & 0xff))
            }
        }
        guard bytes.count == 16 else { throw PairingError.malformed }
        let port = Int(bytes[4]) << 8 | Int(bytes[5])
        guard port > 0 else { throw PairingError.malformed }
        let host = bytes[0..<4].map(String.init).joined(separator: ".")
        guard SyncHost.isLocal(host) else { throw PairingError.notLocal }
        return manualOffer(secret: Data(bytes[6...]), hosts: [host], port: port, macID: "")
    }

    /// Mac 端生成手动码对应的配对信息时也走这里。
    public static func manualOffer(secret: Data, hosts: [String], port: Int, macID: String) -> PairingOffer {
        PairingOffer(
            pairID: SyncCrypto.hex(SyncCrypto.derive(from: secret, info: "manual-pair-id", count: 8)),
            key: SyncCrypto.derive(from: secret, info: "manual-pair-key", count: SyncCrypto.keyLength),
            macID: macID, hosts: hosts, port: port
        )
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        return Data(base64Encoded: base64)
    }
}
