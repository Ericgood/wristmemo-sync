import CryptoKit
import Foundation

/// 同步用到的全部密码学运算，只用系统自带的 CryptoKit。
public enum SyncCrypto {
    public static let keyLength = 32
    public static let nonceLength = 32

    public static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    public static func sha256Hex(_ data: Data) -> String {
        hex(Data(SHA256.hash(data: data)))
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// 从配对密钥派生 TLS 用的预共享密钥，不直接拿配对密钥上线。
    public static func tlsKey(from key: Data) -> Data {
        derive(from: key, info: "tls-psk", count: keyLength)
    }

    /// TLS 握手里报的身份名：每对设备一个。
    public static func tlsIdentity(pairID: String) -> String {
        "wm1:" + pairID
    }

    /// 握手后服务端读不到「这次用的是哪把密钥」，所以再用密钥对服务端给的随机数算一次 HMAC，证明自己是哪一对。
    public static func proof(key: Data, nonce: Data, pairID: String) -> Data {
        var message = Data("wm1-bind\u{0}".utf8)
        message.append(Data(pairID.utf8))
        message.append(0)
        message.append(nonce)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    public static func isValidProof(_ proof: Data, key: Data, nonce: Data, pairID: String) -> Bool {
        var message = Data("wm1-bind\u{0}".utf8)
        message.append(Data(pairID.utf8))
        message.append(0)
        message.append(nonce)
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message, using: SymmetricKey(data: key))
    }

    static func derive(from secret: Data, info: String, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data("wristmemo-sync-v1".utf8),
            info: Data(info.utf8),
            outputByteCount: count
        )
        return key.withUnsafeBytes { Data($0) }
    }
}

/// 边收边算 SHA-256，用来校验分块传来的文件。
public struct StreamingSHA256: Sendable {
    private var hasher = SHA256()

    public init() {}

    public mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    public func finalizeHex() -> String {
        SyncCrypto.hex(Data(hasher.finalize()))
    }
}
