import Foundation
import SystemConfiguration

/// 这台 Mac 在局域网里怎么被找到。
public enum HostAddresses {
    /// 给人看的电脑名，例如「Eric 的 MacBook Pro」。
    public static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    /// `.local` 主机名，由系统自己在局域网里应答，不需要我们做任何广播。
    public static func localHostName() -> String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return name + ".local"
    }

    /// 当前局域网 IPv4 地址（不含回环和自动分配的 169.254）。
    public static func ipv4Addresses() -> [[UInt8]] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        var result: [(name: String, address: [UInt8])] = []
        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer -> [UInt8] in
                let value = UInt32(bigEndian: pointer.pointee.sin_addr.s_addr)
                return [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
            }
            guard !(bytes[0] == 169 && bytes[1] == 254) else { continue }
            result.append((String(cString: interface.pointee.ifa_name), bytes))
        }
        // 只要有线和 Wi-Fi（en 开头）的地址；VPN、代理软件的虚拟网卡（utun 等）手机连不到，不告诉手机
        let physical = result.filter { $0.name.hasPrefix("en") }.sorted { $0.name < $1.name }
        return (physical.isEmpty ? result : physical).map(\.address)
    }

    /// 手机依次尝试的地址：先主机名，再各个 IP。
    public static func candidates() -> (hosts: [String], primaryIPv4: [UInt8]?) {
        let addresses = ipv4Addresses()
        let hosts = (localHostName().map { [$0] } ?? []) + addresses.map { $0.map(String.init).joined(separator: ".") }
        return (Array(hosts.prefix(8)), addresses.first)
    }

    /// 记录文件夹放在这些位置时要先提醒用户：受系统保护的位置后台程序写入会弹确认，云盘还会把文字再传到云端。
    public static func libraryWarnings(for path: String, home: String = NSHomeDirectory()) -> [String] {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        func isInside(_ folder: String) -> Bool { standardized == folder || standardized.hasPrefix(folder + "/") }
        var warnings: [String] = []
        var cloud = ["\(home)/Library/Mobile Documents", "\(home)/Library/CloudStorage", "\(home)/Dropbox", "\(home)/OneDrive",
                     "\(home)/Google Drive"]
        // 打开了 iCloud「桌面与文稿」同步时，这两个文件夹里的东西也会上云
        cloud += iCloudSyncedFolders(home: home)
        if cloud.contains(where: isInside) {
            warnings.append("cloud_folder")
        }
        if ["\(home)/Documents", "\(home)/Desktop", "\(home)/Downloads"].contains(where: isInside) {
            warnings.append("protected_folder")
        }
        return warnings
    }

    /// 被 iCloud「桌面与文稿」同步的文件夹（没开就是空的）。
    public static func iCloudSyncedFolders(home: String = NSHomeDirectory()) -> [String] {
        ["Desktop", "Documents"].filter {
            FileManager.default.fileExists(atPath: "\(home)/Library/Mobile Documents/com~apple~CloudDocs/\($0)")
        }.map { "\(home)/\($0)" }
    }
}
