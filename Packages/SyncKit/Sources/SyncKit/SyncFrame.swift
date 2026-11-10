import Foundation

public enum SyncFrameError: Error, Equatable, Sendable {
    case unknownType(UInt8)
    case tooLarge(Int)
}

/// 线上的一帧：1 字节类型 + 4 字节大端长度 + 内容。JSON 消息和文件正文分开，正文不做 Base64。
public enum SyncFrame: Equatable, Sendable {
    case message(Data)
    case chunk(Data)

    public static let maxMessageLength = 8 * 1024 * 1024
    public static let maxChunkLength = 1024 * 1024
    static let headerLength = 5

    var typeByte: UInt8 {
        switch self {
        case .message: 1
        case .chunk: 2
        }
    }

    var payload: Data {
        switch self {
        case .message(let data), .chunk(let data): data
        }
    }

    public func encoded() -> Data {
        let body = payload
        var data = Data(capacity: Self.headerLength + body.count)
        data.append(typeByte)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(body)
        return data
    }
}

/// 把陆续收到的字节拼回一帧一帧。一次收到的数据不一定正好是一帧。
public struct SyncFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// 缓冲区里有完整的一帧就取出来，否则返回 nil 等更多数据。
    public mutating func next() throws -> SyncFrame? {
        guard buffer.count >= SyncFrame.headerLength else { return nil }
        let type = buffer[buffer.startIndex]
        let length = buffer[(buffer.startIndex + 1)..<(buffer.startIndex + SyncFrame.headerLength)]
            .reduce(0) { ($0 << 8) | Int($1) }
        let limit: Int
        switch type {
        case 1: limit = SyncFrame.maxMessageLength
        case 2: limit = SyncFrame.maxChunkLength
        default: throw SyncFrameError.unknownType(type)
        }
        guard length <= limit else { throw SyncFrameError.tooLarge(length) }
        guard buffer.count >= SyncFrame.headerLength + length else { return nil }
        let start = buffer.startIndex + SyncFrame.headerLength
        let body = Data(buffer[start..<(start + length)])
        buffer = Data(buffer[(start + length)...])
        return type == 1 ? .message(body) : .chunk(body)
    }
}
