import Foundation
import Testing
@testable import SyncKit

struct LibraryStoreTests {
    let directory = TemporaryDirectory()
    var store: LibraryStore { LibraryStore(root: directory.url.appendingPathComponent("WristMemo")) }
    let phone = LibrarySource(deviceName: "测试 iPhone", deviceID: "phone-1")

    /// 模拟收到并暂存一批文件。
    func stage(_ source: MemorySource, in store: LibraryStore) throws {
        for file in source.syncManifest.files where store.missing(from: source.syncManifest).contains(file.path) {
            let writer = try store.stagingWriter(for: file)
            try writer.append(source.contents[file.path] ?? Data())
            try writer.finish()
        }
    }

    @Test func firstCommitWritesFilesDocsAndManifest() throws {
        let source = MemorySource([dayOne: "# 11 月 8 日\n", dayOneJSON: "{}\n"])
        #expect(Set(store.missing(from: source.syncManifest)) == [dayOne, dayOneJSON])
        try stage(source, in: store)
        #expect(store.missing(from: source.syncManifest).isEmpty)

        let summary = try store.commit(source.syncManifest, source: phone)
        #expect(Set(summary.written) == [dayOne, dayOneJSON])
        #expect(text(at: store.url(for: dayOne)) == "# 11 月 8 日\n")
        #expect(store.currentManifest() == source.syncManifest)
        #expect(store.manifestInfo()?.source == phone)
        #expect(text(at: store.root.appendingPathComponent("README.md"))?.contains("只读镜像") == true)
        #expect(text(at: store.root.appendingPathComponent("AGENTS.md"))?.contains("数据") == true)
        let index = try #require(text(at: store.root.appendingPathComponent("index.md")))
        #expect(index.contains("[2026-11-08](days/2026/11/2026-11-08.md)"))
        #expect(index.contains("共 1 天"))
        #expect(FileManager.default.fileExists(atPath: store.root.appendingPathComponent("notes").path))
        // 暂存区用完即清
        #expect(!FileManager.default.fileExists(atPath: store.stagingDirectory.path))
    }

    @Test func unchangedFilesAreNotRewritten() throws {
        let first = MemorySource([dayOne: "一", dayTwo: "二"])
        try stage(first, in: store)
        try store.commit(first.syncManifest, source: phone)
        let before = try FileManager.default.attributesOfItem(atPath: store.url(for: dayOne).path)[.modificationDate] as? Date

        let second = MemorySource([dayOne: "一", dayTwo: "二（更新）"])
        #expect(store.missing(from: second.syncManifest) == [dayTwo])
        try stage(second, in: store)
        let summary = try store.commit(second.syncManifest, source: phone)
        #expect(summary.written == [dayTwo])
        #expect(summary.conflicts.isEmpty)
        let after = try FileManager.default.attributesOfItem(atPath: store.url(for: dayOne).path)[.modificationDate] as? Date
        #expect(before == after)
        #expect(text(at: store.url(for: dayTwo)) == "二（更新）")
    }

    @Test func userEditsArePreservedInConflictsBeforeOverwrite() throws {
        let first = MemorySource([dayOne: "原文"])
        try stage(first, in: store)
        try store.commit(first.syncManifest, source: phone)
        try Data("我手改过".utf8).write(to: store.url(for: dayOne))

        let second = MemorySource([dayOne: "新版本"])
        try stage(second, in: store)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = try store.commit(second.syncManifest, source: phone, now: now)
        #expect(summary.conflicts == [dayOne])
        #expect(text(at: store.url(for: dayOne)) == "新版本")
        let preserved = store.root.appendingPathComponent("conflicts/\(LibraryStore.stamp(now))/\(dayOne)")
        #expect(text(at: preserved) == "我手改过")
    }

    @Test func removedDaysMoveToArchiveAndNotesAreNeverTouched() throws {
        let first = MemorySource([dayOne: "一", dayTwo: "二"])
        try stage(first, in: store)
        try store.commit(first.syncManifest, source: phone)
        let note = store.root.appendingPathComponent("notes/我的笔记.md")
        try Data("别动".utf8).write(to: note)

        let second = MemorySource([dayTwo: "二"])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = try store.commit(second.syncManifest, source: phone, now: now)
        #expect(summary.archived == [dayOne])
        #expect(summary.written.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.url(for: dayOne).path))
        #expect(text(at: store.root.appendingPathComponent("archive/\(LibraryStore.stamp(now))/\(dayOne)")) == "一")
        #expect(text(at: note) == "别动")
        #expect(store.currentManifest() == second.syncManifest)
    }

    @Test func commitFailsAsAWholeWhenAFileIsMissing() throws {
        let source = MemorySource([dayOne: "一", dayTwo: "二"])
        let onlyFirst = try #require(source.syncManifest.files.first { $0.path == dayOne })
        let writer = try store.stagingWriter(for: onlyFirst)
        try writer.append(Data("一".utf8))
        try writer.finish()
        #expect(throws: SyncError.missingFile) { try store.commit(source.syncManifest, source: phone) }
        #expect(!FileManager.default.fileExists(atPath: store.url(for: dayOne).path))
        #expect(store.currentManifest() == .empty)
        // 暂存的那个文件还在，下次不用重传
        #expect(store.missing(from: source.syncManifest) == [dayTwo])
    }

    @Test func stagingRejectsWrongHashAndWrongSize() throws {
        let file = SyncFile(path: dayOne, sha256: SyncCrypto.sha256Hex(Data("正确".utf8)), size: Data("正确".utf8).count)
        let wrongHash = try store.stagingWriter(for: file)
        try wrongHash.append(Data("错误".utf8))
        #expect(throws: SyncError.hashMismatch) { try wrongHash.finish() }

        let tooLong = try store.stagingWriter(for: file)
        #expect(throws: SyncError.sizeMismatch) { try tooLong.append(Data("正确而且多了".utf8)) }

        let tooShort = try store.stagingWriter(for: file)
        try tooShort.append(Data("正".utf8))
        #expect(throws: SyncError.sizeMismatch) { try tooShort.finish() }
        #expect(store.missing(from: SyncManifest(files: [file])) == [dayOne])
    }

    @Test func deletedFileOnDiskIsRequestedAgain() throws {
        let source = MemorySource([dayOne: "一"])
        try stage(source, in: store)
        try store.commit(source.syncManifest, source: phone)
        try FileManager.default.removeItem(at: store.url(for: dayOne))
        #expect(store.missing(from: source.syncManifest) == [dayOne])
    }

    @Test func corruptManifestIsTreatedAsEmptyAndExistingFilesArePreserved() throws {
        let first = MemorySource([dayOne: "旧内容"])
        try stage(first, in: store)
        try store.commit(first.syncManifest, source: phone)
        try Data("不是 JSON".utf8).write(to: store.manifestURL)
        #expect(store.currentManifest() == .empty)

        let second = MemorySource([dayOne: "新内容"])
        try stage(second, in: store)
        let summary = try store.commit(second.syncManifest, source: phone)
        #expect(summary.conflicts == [dayOne])
        #expect(text(at: store.url(for: dayOne)) == "新内容")
    }

    @Test func refusesToWriteThroughSymlinks() throws {
        try store.prepare()
        let outside = directory.url.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: store.root.appendingPathComponent("days"), withDestinationURL: outside)

        let source = MemorySource([dayOne: "一"])
        try stage(source, in: store)
        #expect(throws: SyncError.libraryUnavailable) { try store.commit(source.syncManifest, source: phone) }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: outside.path))?.isEmpty == true)
    }

    @Test func existingReadmeInTheFolderIsBackedUpNotSilentlyReplaced() throws {
        // 用户选了一个已经有自己 README 的文件夹
        try store.prepare()
        try Data("# 我的笔记库\n".utf8).write(to: store.root.appendingPathComponent("README.md"))
        #expect(store.hasForeignContent())
        let source = MemorySource([dayOne: "一"])
        try stage(source, in: store)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = try store.commit(source.syncManifest, source: phone, now: now)
        #expect(summary.conflicts == ["README.md"])
        #expect(text(at: store.root.appendingPathComponent("conflicts/\(LibraryStore.stamp(now))/README.md")) == "# 我的笔记库\n")
        #expect(text(at: store.root.appendingPathComponent("README.md"))?.contains("只读镜像") == true)
        #expect(!store.hasForeignContent())

        // 我们自己写的 index.md 每次同步都会变，这不算冲突；用户改了 README 才算
        let second = MemorySource([dayOne: "一", dayTwo: "二"])
        try stage(second, in: store)
        #expect(try store.commit(second.syncManifest, source: phone, now: now.addingTimeInterval(60)).conflicts.isEmpty)
        try Data("我改过的说明".utf8).write(to: store.root.appendingPathComponent("README.md"))
        let third = MemorySource([dayOne: "一", dayTwo: "二（更新）"])
        try stage(third, in: store)
        #expect(try store.commit(third.syncManifest, source: phone, now: now.addingTimeInterval(120)).conflicts == ["README.md"])
    }

    @Test func invalidManifestIsRejectedBeforeTouchingDisk() {
        let bad = SyncManifest(files: [SyncFile(path: "../escape.md", sha256: String(repeating: "a", count: 64), size: 0)])
        #expect(throws: SyncError.invalidPath) { try store.commit(bad, source: phone) }
    }
}
