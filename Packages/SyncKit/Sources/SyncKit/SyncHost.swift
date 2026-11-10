import Foundation

/// 判断一个地址是不是「局域网里的」。同步只走局域网，二维码和对方报来的地址都要先过这一关。
public enum SyncHost {
    public static func isLocal(_ host: String) -> Bool {
        let name = host.lowercased()
        guard !name.isEmpty, name.count <= 255 else { return false }
        if let ipv4 = ipv4(name) { return isPrivate(ipv4) }
        if name.contains(":") { return isLocalIPv6(name) }
        // 主机名只认 `.local`（由局域网里的设备自己应答），不认普通域名
        guard name.hasSuffix(".local"), name.count > 6 else { return false }
        return name.dropLast(6).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private static func ipv4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { part in part.count <= 3 && part.allSatisfy(\.isNumber) ? UInt8(part) : nil }
        return bytes.count == 4 ? bytes : nil
    }

    /// 私网（10/8、172.16/12、192.168/16）、链路本地（169.254/16）和本机回环。
    private static func isPrivate(_ address: [UInt8]) -> Bool {
        switch (address[0], address[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): true
        case (172, 16...31): true
        default: false
        }
    }

    /// 链路本地（fe80::/10）、本地唯一地址（fc00::/7）和回环。
    private static func isLocalIPv6(_ text: String) -> Bool {
        let address = text.split(separator: "%").first.map(String.init) ?? text
        guard address.allSatisfy({ $0.isHexDigit || $0 == ":" }) else { return false }
        if address == "::1" { return true }
        guard let first = address.split(separator: ":").first, let value = UInt16(first, radix: 16) else { return false }
        return value & 0xffc0 == 0xfe80 || value & 0xfe00 == 0xfc00
    }
}
