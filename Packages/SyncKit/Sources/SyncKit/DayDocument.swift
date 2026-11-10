import Foundation

/// 一天记录的结构化版本（`days/年/月/日期.json`）。手机生成，Mac 端的搜索和命令行读取。
/// 时间都是带时区的 ISO 8601；同样的数据每次生成的字节完全一样，这样没变化的日子不会被重传。
public struct DayDocument: Codable, Equatable, Sendable {
    public static let currentSchema = 1

    public struct Review: Codable, Equatable, Sendable {
        public var text: String
        public var createdAt: String

        public init(text: String, createdAt: String) {
            self.text = text
            self.createdAt = createdAt
        }
    }

    public struct Highlight: Codable, Equatable, Sendable {
        public var time: String?
        public var text: String

        public init(time: String?, text: String) {
            self.time = time
            self.text = text
        }
    }

    public struct Scene: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        /// 场景类型：conversation、meeting、video 等
        public var kind: String
        /// 声音来源：me（本人）、media（外放）、others（旁人）、none（无人声）
        public var source: String
        public var text: String
        public var people: String?

        public init(from: String, to: String, kind: String, source: String, text: String, people: String?) {
            self.from = from
            self.to = to
            self.kind = kind
            self.source = source
            self.text = text
            self.people = people
        }
    }

    public struct Piece: Codable, Equatable, Sendable {
        /// 这句话开始的时刻，`HH:mm:ss`
        public var at: String
        public var text: String
        /// 识别置信度，0 到 1；低于 0.65 的句子 App 里显示为「听不清」
        public var confidence: Double?

        public init(at: String, text: String, confidence: Double?) {
            self.at = at
            self.text = text
            self.confidence = confidence
        }
    }

    public struct Segment: Codable, Equatable, Sendable {
        public var id: String
        public var start: String
        public var duration: Double
        /// watch 或 phone
        public var source: String
        public var locale: String?
        /// 原音还在不在手机上（过了保留期会被删，文字仍在）。原音本身从不同步。
        public var audioOnPhone: Bool
        public var pieces: [Piece]

        public init(id: String, start: String, duration: Double, source: String, locale: String?, audioOnPhone: Bool, pieces: [Piece]) {
            self.id = id
            self.start = start
            self.duration = duration
            self.source = source
            self.locale = locale
            self.audioOnPhone = audioOnPhone
            self.pieces = pieces
        }
    }

    public struct Hour: Codable, Equatable, Sendable {
        public var start: String
        /// `HH:mm`
        public var label: String
        public var summary: String?
        public var highlights: [Highlight]
        public var scenes: [Scene]
        public var marks: [String]
        /// 地点、心率等上下文的一行文字；用户没打开「同步健康与地点」时为 nil
        public var context: String?
        public var segments: [Segment]

        public init(start: String, label: String, summary: String?, highlights: [Highlight], scenes: [Scene], marks: [String],
                    context: String?, segments: [Segment]) {
            self.start = start
            self.label = label
            self.summary = summary
            self.highlights = highlights
            self.scenes = scenes
            self.marks = marks
            self.context = context
            self.segments = segments
        }
    }

    public var schema: Int
    /// `yyyy-MM-dd`（公历）
    public var date: String
    public var timeZone: String
    public var review: Review?
    /// 按时间正序
    public var hours: [Hour]

    public init(date: String, timeZone: String, review: Review?, hours: [Hour], schema: Int = DayDocument.currentSchema) {
        self.schema = schema
        self.date = date
        self.timeZone = timeZone
        self.review = review
        self.hours = hours
    }

    /// 固定的编码方式：键排序、缩进，保证同样内容字节一致。
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0a)
        return data
    }

    public static func decode(_ data: Data) throws -> DayDocument {
        try JSONDecoder().decode(DayDocument.self, from: data)
    }
}
