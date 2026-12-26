import Foundation
import SQLite3
import XCTest
@testable import Clipster

final class DataSafetyTests: XCTestCase {
    private var workspace: URL!

    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ClipsterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: workspace)
    }

    func testArchiveAndRestoreMoveCompleteRowsIncludingItemsOutsideCache() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let data = Data("file contents".utf8)
        let oldFile = ClipboardItem(
            content: .fileURL(workspace.appendingPathComponent("old.txt")),
            timestamp: Date(timeIntervalSince1970: 1_000),
            sourceWindowTitle: "Original window",
            attachmentData: data,
            attachmentFilename: "old.txt",
            formattedContent: Data("formatted".utf8)
        )
        let recent = ClipboardItem(content: .text("new"))
        try database.insertClipboardItem(oldFile)
        try database.insertClipboardItem(recent)
        XCTAssertEqual(database.loadRecentUnpinnedItems(limit: 1).map(\.id), [recent.id])

        XCTAssertEqual(try database.archiveItems(withIDs: [oldFile.id]), 1)
        XCTAssertNil(database.loadInlineAttachment(for: oldFile.id))
        let archived = try XCTUnwrap(database.getRecentlyDeletedItem(oldFile.id))
        XCTAssertEqual(archived.attachmentData, data)
        XCTAssertEqual(archived.formattedContent, oldFile.formattedContent)
        XCTAssertEqual(archived.sourceWindowTitle, oldFile.sourceWindowTitle)
        XCTAssertEqual(archived.timestamp, oldFile.timestamp)

        try database.restoreFromRecentlyDeleted(oldFile.id)
        XCTAssertNil(database.getRecentlyDeletedItem(oldFile.id))
        XCTAssertEqual(database.loadInlineAttachment(for: oldFile.id), data)
    }

    func testArchivingBatchRollsBackOnFailedInsert() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let first = ClipboardItem(content: .text("keep this"))
        let second = ClipboardItem(content: .text("also keep this"))
        try database.insertClipboardItem(first)
        try database.insertClipboardItem(second)
        try runSQL("""
            CREATE TRIGGER reject_archive BEFORE INSERT ON recently_deleted
            WHEN NEW.id = '\(second.id.uuidString)'
            BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
            """, in: workspace)
        XCTAssertThrowsError(try database.archiveItems(withIDs: [first.id, second.id]))
        XCTAssertEqual(database.countAllClipboardItems(), 2)
        XCTAssertTrue(database.loadRecentlyDeletedItems().isEmpty)
    }

    func testIgnoredArchiveInsertCannotDeleteOriginalDuringClear() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let item = ClipboardItem(content: .text("keep this"))
        try database.insertClipboardItem(item)
        try runSQL("""
            CREATE TRIGGER ignore_archive BEFORE INSERT ON recently_deleted
            BEGIN SELECT RAISE(IGNORE); END;
            """, in: workspace)
        XCTAssertThrowsError(try database.clearAllItems())
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [item.id])
    }

    func testRestoreRollsBackWhenArchiveDeleteFails() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let item = ClipboardItem(content: .text("keep this"))
        try database.insertClipboardItem(item)
        try database.clearNonPinnedItems()
        try runSQL("""
            CREATE TRIGGER reject_archive_delete BEFORE DELETE ON recently_deleted
            BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
            """, in: workspace)
        XCTAssertThrowsError(try database.restoreFromRecentlyDeleted(item.id))
        XCTAssertNotNil(database.getRecentlyDeletedItem(item.id))
        XCTAssertEqual(database.countAllClipboardItems(), 0)
    }

    func testLegacyDuplicatesDoNotOverwriteEitherCopyOnRestore() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let active = ClipboardItem(content: .text("active copy"))
        try database.insertClipboardItem(active)
        _ = try database.archiveItems(withIDs: [active.id])
        try database.insertClipboardItem(ClipboardItem(id: active.id, content: .text("another copy")))

        XCTAssertThrowsError(try database.restoreFromRecentlyDeleted(active.id))
        XCTAssertEqual(database.loadAllClipboardItems().first?.content, .text("another copy"))
        XCTAssertEqual(database.getRecentlyDeletedItem(active.id)?.content, .text("active copy"))
    }

    func testMergeKeepsLocalStateForIDsPresentInEitherTable() throws {
        let liveDirectory = workspace.appendingPathComponent("live")
        let backupDirectory = workspace.appendingPathComponent("backup")
        let live = DatabaseManager(supportDirectory: liveDirectory)
        let backup = DatabaseManager(supportDirectory: backupDirectory)
        let active = ClipboardItem(content: .text("locally active"))
        let archived = ClipboardItem(content: .text("locally archived"))
        let incoming = ClipboardItem(content: .text("new item"))
        try live.insertClipboardItem(active)
        try live.insertClipboardItem(archived)
        _ = try live.archiveItems(withIDs: [archived.id])
        for item in [active, archived, incoming] { try backup.insertClipboardItem(item) }
        _ = try backup.archiveItems(withIDs: [active.id])

        let snapshot = backupDirectory.appendingPathComponent("clipster.db")
        try live.mergeContents(from: snapshot)
        try live.mergeContents(from: snapshot)
        XCTAssertEqual(Set(live.loadAllClipboardItems().map(\.id)), [active.id, incoming.id])
        XCTAssertEqual(live.loadRecentlyDeletedItems().map(\.id), [archived.id])
    }

    func testNewerUnmappedColumnPreventsLossWhenArchiving() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let item = ClipboardItem(content: .text("future clip"))
        try database.insertClipboardItem(item)
        try runSQL("ALTER TABLE clipboard_history ADD COLUMN future_data TEXT DEFAULT 'keep me';", in: workspace)
        XCTAssertThrowsError(try database.archiveItems(withIDs: [item.id]))
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [item.id])
        XCTAssertTrue(database.loadRecentlyDeletedItems().isEmpty)
    }

    func testNewerDatabaseCanBeReadButCannotBeModified() throws {
        let item = ClipboardItem(content: .text("future clip"))
        do {
            let database = DatabaseManager(supportDirectory: workspace)
            try database.insertClipboardItem(item)
            try runSQL("INSERT INTO schema_version VALUES (99);", in: workspace)
        }
        let database = DatabaseManager(supportDirectory: workspace)
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [item.id])
        XCTAssertThrowsError(try database.archiveItems(withIDs: [item.id]))
        XCTAssertThrowsError(try database.insertClipboardItem(ClipboardItem(content: .text("should not write"))))
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [item.id])
    }

    func testLegacyDatabaseReopensAndArchivesWithoutChangingExistingClips() throws {
        let item = ClipboardItem(content: .text("from an older app"))
        do {
            let database = DatabaseManager(supportDirectory: workspace)
            try database.insertClipboardItem(item)
            try runSQL("""
                ALTER TABLE clipboard_history DROP COLUMN source_window_title;
                ALTER TABLE recently_deleted DROP COLUMN source_window_title;
                ALTER TABLE clipboard_history DROP COLUMN formatted_content;
                ALTER TABLE recently_deleted DROP COLUMN formatted_content;
                UPDATE schema_version SET version = 1;
                """, in: workspace)
        }
        let reopened = DatabaseManager(supportDirectory: workspace)
        XCTAssertEqual(reopened.loadAllClipboardItems().map(\.content), [item.content])
        XCTAssertEqual(try reopened.archiveItems(withIDs: [item.id]), 1)
        try reopened.restoreFromRecentlyDeleted(item.id)
        XCTAssertEqual(reopened.loadAllClipboardItems().map(\.content), [item.content])
    }

    func testLegacyJSONMigrationPreservesLiveAndArchivedClips() throws {
        let active = ClipboardItem(content: .text("current copy"))
        let archived = ClipboardItem(content: .text("archived copy"))
        do {
            let database = DatabaseManager(supportDirectory: workspace)
            try database.insertClipboardItem(active)
            try database.insertClipboardItem(archived)
            _ = try database.archiveItems(withIDs: [archived.id])
        }
        let imported = ClipboardItem(content: .text("legacy clip"))
        let oldActive = ClipboardItem(id: active.id, content: .text("outdated copy"))
        let legacy = workspace.appendingPathComponent("history.json")
        try JSONEncoder().encode([oldActive, archived, imported]).write(to: legacy)

        let migrated = DatabaseManager(supportDirectory: workspace)
        XCTAssertEqual(Set(migrated.loadAllClipboardItems().map(\.id)), [active.id, imported.id])
        XCTAssertTrue(migrated.loadAllClipboardItems().contains { $0.content == active.content })
        XCTAssertNotNil(migrated.getRecentlyDeletedItem(archived.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".migration_completed").path))
    }

    func testRetentionHandlesBothTimestampFormatsAndKeepsSharedAttachments() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let settings = SettingsStore(supportDirectory: workspace)
        let file = workspace.appendingPathComponent("example.txt")
        let data = Data("keep the attachment".utf8)
        let filename = try XCTUnwrap(settings.saveFilePhysically(data, originalURL: file, for: UUID()))
        let active = ClipboardItem(content: .fileURL(file), physicalFileName: filename)
        let recent = ClipboardItem(content: .fileURL(file), attachmentData: data)
        let expiredJulian = ClipboardItem(content: .fileURL(file), physicalFileName: filename)
        let expiredUnix = ClipboardItem(content: .fileURL(file), attachmentData: data)
        for item in [active, recent, expiredJulian, expiredUnix] { try database.insertClipboardItem(item) }
        _ = try database.archiveItems(withIDs: [recent.id, expiredJulian.id, expiredUnix.id])
        try runSQL("""
            UPDATE recently_deleted SET deleted_timestamp = julianday('now', '-40 days') WHERE id = '\(expiredJulian.id.uuidString)';
            UPDATE recently_deleted SET deleted_timestamp = unixepoch('now', '-40 days') WHERE id = '\(expiredUnix.id.uuidString)';
            """, in: workspace)
        try database.cleanupOldArchivedItems(textRetentionDays: -1, attachmentRetentionDays: 30, settingsStore: settings)
        XCTAssertEqual(database.loadRecentlyDeletedItems().map(\.id), [recent.id])
        XCTAssertEqual(settings.loadFilePhysically(filename: filename), data)
    }

    func testFailedPermanentDeleteKeepsAttachment() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let settings = SettingsStore(supportDirectory: workspace)
        let original = workspace.appendingPathComponent("test.txt")
        let payload = Data("file".utf8)
        let filename = try XCTUnwrap(settings.saveFilePhysically(payload, originalURL: original, for: UUID()))
        let item = ClipboardItem(content: .fileURL(original), physicalFileName: filename)
        try database.insertClipboardItem(item)
        _ = try database.archiveItems(withIDs: [item.id])
        try runSQL("""
            CREATE TRIGGER reject_permanent_delete BEFORE DELETE ON recently_deleted
            BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
            """, in: workspace)
        XCTAssertThrowsError(try database.permanentlyDeleteFromArchive(item.id, settingsStore: settings))
        XCTAssertNotNil(database.getRecentlyDeletedItem(item.id))
        XCTAssertEqual(settings.loadFilePhysically(filename: filename), payload)
    }

    func testLargeTextLengthFiltersUse64BitBounds() throws {
        let database = DatabaseManager(supportDirectory: workspace)
        let item = ClipboardItem(content: .text("short"))
        try database.insertClipboardItem(item)
        func query(min: Int?, max: Int?) -> [UUID] {
            database.queryClipboardItems(
                searchText: "", sourceAppNames: [], pinnedOnly: false, startDate: nil, endDate: nil,
                minTextLength: min, maxTextLength: max
            ).map(\.id)
        }
        XCTAssertEqual(query(min: 2_147_483_648, max: nil), [])
        XCTAssertEqual(query(min: nil, max: Int.max), [item.id])
    }

    private func runSQL(_ sql: String, in directory: URL) throws {
        var connection: OpaquePointer?
        let path = directory.appendingPathComponent("clipster.db").path
        let result = sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(result, SQLITE_OK, "Could not open the test database")
        guard result == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        let step = sqlite3_exec(connection, sql, nil, nil, nil)
        XCTAssertEqual(step, SQLITE_OK, String(cString: sqlite3_errmsg(connection)))
        if step != SQLITE_OK { throw CocoaError(.fileWriteUnknown) }
    }
}
