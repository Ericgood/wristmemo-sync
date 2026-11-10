import Foundation
import SQLite3
import SyncKit

public struct SearchHit: Codable, Equatable, Sendable {
    public let date: String
    /// `HH:mm` 或 `HH:mm:ss`；每日回顾没有时刻
    public let time: String?
    /// transcript（逐句转写）、summary（每小时摘要）、highlight（要点）、scene（场景）、review（每日回顾）
    public let kind: String
    public let text: String
    /// 这一天的 Markdown 文件（相对记录文件夹）
    public let file: String
}

public struct SearchIndexError: Error, CustomStringConvertible {
    public let description: String
}

/// 记录文件夹的全文搜索索引（`.wristmemo/index.sqlite`）。用系统自带的 SQLite，三字分词，中文不用空格也能搜。
/// 索引完全由 `days/*.json` 派生，删掉会自动重建。
public final class SearchIndex {
    private var database: OpaquePointer?
    private let library: LibraryStore
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(library: LibraryStore) throws {
        self.library = library
        try FileManager.default.createDirectory(at: library.internalDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = library.internalDirectory.appendingPathComponent("index.sqlite").path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw SearchIndexError(description: "打不开搜索索引")
        }
        sqlite3_busy_timeout(database, 5_000)
        try execute("""
            CREATE VIRTUAL TABLE IF NOT EXISTS piece USING fts5(
                text, date UNINDEXED, time UNINDEXED, kind UNINDEXED, path UNINDEXED, tokenize='trigram');
            CREATE TABLE IF NOT EXISTS dayfile(path TEXT PRIMARY KEY, sha256 TEXT NOT NULL);
            """)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    deinit {
        sqlite3_close(database)
    }

    /// 让索引和当前清单一致：只重建内容变了的那几天。返回重建了多少天。
    @discardableResult
    public func refresh() throws -> Int {
        let wanted = Dictionary(
            library.currentManifest().files.filter { $0.path.hasPrefix("days/") && $0.path.hasSuffix(".json") }.map { ($0.path, $0.sha256) },
            uniquingKeysWith: { first, _ in first }
        )
        // 先拿到写锁再看现状：后台服务和命令行可能同时刷新，各自看到同一份旧状态会把同一天插两遍
        try execute("BEGIN IMMEDIATE")
        var changedCount = 0
        do {
            var indexed: [String: String] = [:]
            try query("SELECT path, sha256 FROM dayfile", bindings: []) { statement in
                indexed[Self.text(statement, 0) ?? ""] = Self.text(statement, 1) ?? ""
            }
            let stale = indexed.keys.filter { wanted[$0] != indexed[$0] }
            let changed = wanted.keys.filter { wanted[$0] != indexed[$0] }.sorted()
            changedCount = changed.count
            for path in Set(stale).union(changed) {
                try run("DELETE FROM piece WHERE path = ?", bindings: [path])
                try run("DELETE FROM dayfile WHERE path = ?", bindings: [path])
            }
            for path in changed {
                guard let data = try? Data(contentsOf: library.url(for: path)), let document = try? DayDocument.decode(data) else { continue }
                for row in Self.rows(for: document) {
                    try run("INSERT INTO piece(text, date, time, kind, path) VALUES (?, ?, ?, ?, ?)",
                            bindings: [row.text, document.date, row.time, row.kind, path])
                }
                try run("INSERT OR REPLACE INTO dayfile(path, sha256) VALUES (?, ?)", bindings: [path, wanted[path]])
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return changedCount
    }

    /// 一天拆成可搜索的若干行。
    static func rows(for document: DayDocument) -> [(text: String, time: String?, kind: String)] {
        var rows: [(String, String?, String)] = []
        if let review = document.review {
            for line in review.text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                rows.append((String(line), nil, "review"))
            }
        }
        for hour in document.hours {
            if let summary = hour.summary, !summary.isEmpty { rows.append((summary, hour.label, "summary")) }
            for highlight in hour.highlights { rows.append((highlight.text, highlight.time ?? hour.label, "highlight")) }
            for scene in hour.scenes {
                rows.append(([scene.text, scene.people].compactMap { $0 }.joined(separator: " "), scene.from, "scene"))
            }
            for segment in hour.segments {
                for piece in segment.pieces where !piece.text.isEmpty { rows.append((piece.text, piece.at, "transcript")) }
            }
        }
        return rows
    }

    /// 所有词都要出现在同一条里；最新的在前。`from` / `to` 是 `yyyy-MM-dd`（含）。
    public func search(_ text: String, from: String? = nil, to: String? = nil, kinds: [String] = [], limit: Int = 20) throws -> [SearchHit] {
        let terms = text.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        var conditions: [String] = []
        var bindings: [String?] = []
        // 三个字以上走全文索引；更短的词索引帮不上，退回逐条比对
        let phrases = terms.filter { $0.count >= 3 }.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        if !phrases.isEmpty {
            conditions.append("piece MATCH ?")
            bindings.append(phrases.joined(separator: " AND "))
        }
        for term in terms where term.count < 3 {
            conditions.append(#"text LIKE ? ESCAPE '\'"#)
            let escaped = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            bindings.append("%\(escaped)%")
        }
        if let from {
            conditions.append("date >= ?")
            bindings.append(from)
        }
        if let to {
            conditions.append("date <= ?")
            bindings.append(to)
        }
        if !kinds.isEmpty {
            conditions.append("kind IN (" + kinds.map { _ in "?" }.joined(separator: ", ") + ")")
            bindings += kinds
        }
        let sql = "SELECT date, time, kind, text, path FROM piece WHERE " + conditions.joined(separator: " AND ")
            + " ORDER BY date DESC, time DESC LIMIT \(max(1, min(limit, 200)))"
        var hits: [SearchHit] = []
        try query(sql, bindings: bindings) { statement in
            let path = Self.text(statement, 4) ?? ""
            hits.append(SearchHit(
                date: Self.text(statement, 0) ?? "", time: Self.text(statement, 1), kind: Self.text(statement, 2) ?? "",
                text: Self.text(statement, 3) ?? "",
                file: path.hasSuffix(".json") ? String(path.dropLast(5)) + ".md" : path
            ))
        }
        return hits
    }

    // MARK: - SQLite

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func run(_ sql: String, bindings: [String?]) throws {
        try query(sql, bindings: bindings) { _ in }
    }

    private func query(_ sql: String, bindings: [String?], row: (OpaquePointer?) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            if let value {
                sqlite3_bind_text(statement, Int32(index + 1), value, -1, Self.transient)
            } else {
                sqlite3_bind_null(statement, Int32(index + 1))
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw lastError()
            }
        }
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private func lastError() -> SearchIndexError {
        SearchIndexError(description: String(cString: sqlite3_errmsg(database)))
    }
}

public struct DayInfo: Codable, Equatable, Sendable {
    public let date: String
    public let file: String
    public let hasReview: Bool
    public let hours: Int
    public let sentences: Int
}

/// 直接读记录文件夹里的某一天。
public struct LibraryReader: Sendable {
    public let library: LibraryStore

    public init(library: LibraryStore) {
        self.library = library
    }

    /// 清单里所有的日期，最新的在前。
    public func dates() -> [String] {
        library.currentManifest().files
            .filter { $0.path.hasPrefix("days/") && $0.path.hasSuffix(".md") }
            .compactMap { $0.path.split(separator: "/").last.map { String($0.dropLast(3)) } }
            .sorted(by: >)
    }

    public func days(from: String? = nil, to: String? = nil) -> [DayInfo] {
        dates()
            .filter { date in (from.map { $0 <= date } ?? true) && (to.map { date <= $0 } ?? true) }
            .map { date in
                let document = self.document(date)
                return DayInfo(
                    date: date, file: SyncPath.day(date, extension: "md"), hasReview: document?.review != nil,
                    hours: document?.hours.count ?? 0,
                    sentences: document?.hours.reduce(0) { $0 + $1.segments.reduce(0) { $0 + $1.pieces.count } } ?? 0
                )
            }
    }

    public func markdown(_ date: String) -> String? {
        guard Self.isDate(date), let data = try? Data(contentsOf: library.url(for: SyncPath.day(date, extension: "md"))) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func document(_ date: String) -> DayDocument? {
        guard Self.isDate(date), let data = try? Data(contentsOf: library.url(for: SyncPath.day(date, extension: "json"))) else { return nil }
        return try? DayDocument.decode(data)
    }

    /// 一天的概览：当日回顾，加每小时的摘要、场景和要点，不含逐句转写。
    /// 真实的一天转写有几十万字，直接整篇读会撑爆 AI 助手的上下文，所以默认只给概览，原文按小时取。
    public static func overview(_ document: DayDocument) -> String {
        var sections = ["# \(document.date) 概览"]
        if let review = document.review { sections.append("## 当日回顾\n\n\(review.text)") }
        for hour in document.hours {
            var lines = ["## \(hour.label)"]
            if let summary = hour.summary, !summary.isEmpty { lines.append("摘要：\(summary)") }
            if let context = hour.context { lines.append(context) }
            if !hour.scenes.isEmpty {
                lines.append("场景：\n" + hour.scenes.map { scene in
                    "- \(scene.from)–\(scene.to) [\(scene.kind) / \(scene.source)] \(scene.text)" + (scene.people.map { "（\($0)）" } ?? "")
                }.joined(separator: "\n"))
            }
            if !hour.highlights.isEmpty {
                lines.append("要点：\n" + hour.highlights.map { "- " + [$0.time, $0.text].compactMap { $0 }.joined(separator: " ") }.joined(separator: "\n"))
            }
            if !hour.marks.isEmpty { lines.append("手表标记：\(hour.marks.count) 处") }
            let sentences = hour.segments.reduce(0) { $0 + $1.pieces.count }
            lines.append(sentences > 0
                ? "转写：\(sentences) 句，原文用 `wristmemo day \(document.date) --hour \(hour.label.prefix(2))` 查看"
                : "转写：这一小时没有识别出文字")
            sections.append(lines.joined(separator: "\n\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// 某一小时的全部内容，含逐句转写。置信度低的句子标「听不清」。
    public static func hourDetail(_ document: DayDocument, hour label: String) -> String? {
        let wanted = String(label.prefix(2))
        guard let hour = document.hours.first(where: { $0.label.hasPrefix(wanted) }) else { return nil }
        var lines = ["# \(document.date) \(hour.label)"]
        if let summary = hour.summary, !summary.isEmpty { lines.append("摘要（AI 生成）：\(summary)") }
        if !hour.scenes.isEmpty {
            lines.append("场景（AI 生成；来源 me=本人，media=外放，others=旁人，none=无人声）：\n" + hour.scenes.map { scene in
                "- \(scene.from)–\(scene.to) [\(scene.kind) / \(scene.source)] \(scene.text)" + (scene.people.map { "（\($0)）" } ?? "")
            }.joined(separator: "\n"))
        }
        if !hour.highlights.isEmpty {
            lines.append("要点（AI 生成）：\n" + hour.highlights.map { "- " + [$0.time, $0.text].compactMap { $0 }.joined(separator: " ") }.joined(separator: "\n"))
        }
        let spoken = hour.segments.flatMap { segment in
            segment.pieces.map { piece in
                "- \(piece.at) \(piece.text)" + ((piece.confidence ?? 1) < 0.65 ? "（听不清）" : "")
            }
        }
        lines.append(spoken.isEmpty ? "转写：这一小时没有识别出文字" : "转写（语音识别，可能有错字）：\n" + spoken.joined(separator: "\n"))
        return lines.joined(separator: "\n\n") + "\n"
    }

    /// 只接受 `yyyy-MM-dd`，这样用户输入拼不出文件夹以外的路径。
    public static func isDate(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0].count == 4 && parts[1].count == 2 && parts[2].count == 2
            && parts.allSatisfy { $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }
}
