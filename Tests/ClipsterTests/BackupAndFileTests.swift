import Foundation
import SQLite3
import XCTest
@testable import Clipster

final class BackupAndFileTests: XCTestCase {
    private var workspace: URL!

    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ClipsterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: workspace)
    }

    func testFailedRollbackRetainsOriginalDatabaseSettingsAndAttachments() throws {
        let liveDirectory = workspace.appendingPathComponent("live")
        let database = DatabaseManager(supportDirectory: liveDirectory)
        let settings = SettingsStore(supportDirectory: liveDirectory)
        settings.maxFileSize = 10
        let payload = Data("original attachment".utf8)
        let original = workspace.appendingPathComponent("test.txt")
        let filename = try XCTUnwrap(settings.saveFilePhysically(payload, originalURL: original, for: UUID()))
        let item = ClipboardItem(content: .fileURL(original), physicalFileName: filename)
        try database.insertClipboardItem(item)

        let importDirectory = workspace.appendingPathComponent("import")
        let importedDatabase = DatabaseManager(supportDirectory: importDirectory)
        try importedDatabase.insertClipboardItem(ClipboardItem(content: .text("incoming")))
        let missingSettings = importDirectory.appendingPathComponent("missing.plist")
        let prepared = makeImport(at: importDirectory, settings: missingSettings)
        let backupService = BackupExportService(fileManager: FailAttachmentRollbackFileManager())
        XCTAssertThrowsError(try backupService.applyImport(
            prepared, mode: .replace, supportDirectoryURL: liveDirectory,
            settingsFileURL: settings.getSettingsFileURL(), attachmentsDirectoryURL: settings.getAttachmentsDirectoryURL(),
            databaseManager: database
        )) { error in
            guard case BackupExportService.BackupExportError.rollbackFailure = error else {
                return XCTFail("Expected rollback failure, got \(error)")
            }
        }

        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: workspace, includingPropertiesForKeys: nil
        ).first { $0.lastPathComponent.hasPrefix("Clipster-Recovery-") })
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("attachments").appendingPathComponent(filename)), payload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.appendingPathComponent("settings.plist").path))
        let recoveredDatabase = DatabaseManager(supportDirectory: recovery)
        XCTAssertEqual(recoveredDatabase.loadAllClipboardItems().map(\.id), [item.id])
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [item.id])
    }

    func testReplaceRejectsNewerBackupBeforeTouchingLiveData() throws {
        let liveDirectory = workspace.appendingPathComponent("live")
        let database = DatabaseManager(supportDirectory: liveDirectory)
        let settings = SettingsStore(supportDirectory: liveDirectory)
        let original = ClipboardItem(content: .text("live content"))
        try database.insertClipboardItem(original)

        let importDirectory = workspace.appendingPathComponent("import")
        let importedDatabase = DatabaseManager(supportDirectory: importDirectory)
        try importedDatabase.insertClipboardItem(ClipboardItem(content: .text("future content")))
        let prepared = makeImport(at: importDirectory)
        var connection: OpaquePointer?
        let open = sqlite3_open_v2(prepared.databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(open, SQLITE_OK)
        _ = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(connection, "INSERT INTO schema_version VALUES (99);", nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try BackupExportService().applyImport(
            prepared, mode: .replace, supportDirectoryURL: liveDirectory,
            settingsFileURL: settings.getSettingsFileURL(), attachmentsDirectoryURL: settings.getAttachmentsDirectoryURL(),
            databaseManager: database
        ))
        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [original.id])
        let directories = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
        XCTAssertFalse(directories.contains { $0.hasPrefix("Clipster-Recovery-") })
    }

    func testReplacingAnOlderDatabaseRestoresClipsAndAttachments() throws {
        let liveDirectory = workspace.appendingPathComponent("live")
        let database = DatabaseManager(supportDirectory: liveDirectory)
        let settings = SettingsStore(supportDirectory: liveDirectory)
        try database.insertClipboardItem(ClipboardItem(content: .text("live content")))

        let importDirectory = workspace.appendingPathComponent("import")
        let importedSettings = SettingsStore(supportDirectory: importDirectory)
        let content = Data("backup attachment".utf8)
        let original = workspace.appendingPathComponent("file.txt")
        let filename = try XCTUnwrap(importedSettings.saveFilePhysically(content, originalURL: original, for: UUID()))
        let physical = ClipboardItem(content: .fileURL(original), physicalFileName: filename)
        let inline = ClipboardItem(content: .fileURL(original), attachmentData: content, attachmentFilename: "file.txt")
        do {
            let importedDatabase = DatabaseManager(supportDirectory: importDirectory)
            try importedDatabase.insertClipboardItem(physical)
            try importedDatabase.insertClipboardItem(inline)
            _ = try importedDatabase.archiveItems(withIDs: [inline.id])
        }

        let backupURL = importDirectory.appendingPathComponent("clipster.db")
        var connection: OpaquePointer?
        let open = sqlite3_open_v2(backupURL.path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(open, SQLITE_OK)
        _ = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(connection, """
            ALTER TABLE clipboard_history DROP COLUMN source_window_title;
            ALTER TABLE recently_deleted DROP COLUMN source_window_title;
            ALTER TABLE clipboard_history DROP COLUMN formatted_content;
            ALTER TABLE recently_deleted DROP COLUMN formatted_content;
            UPDATE schema_version SET version = 1;
            """, nil, nil, nil), SQLITE_OK)

        let prepared = makeImport(at: importDirectory, attachments: importedSettings.getAttachmentsDirectoryURL())
        try BackupExportService().applyImport(
            prepared, mode: .replace, supportDirectoryURL: liveDirectory,
            settingsFileURL: settings.getSettingsFileURL(), attachmentsDirectoryURL: settings.getAttachmentsDirectoryURL(),
            databaseManager: database
        )

        XCTAssertEqual(database.loadAllClipboardItems().map(\.id), [physical.id])
        XCTAssertEqual(database.getRecentlyDeletedItem(inline.id)?.attachmentData, content)
        XCTAssertEqual(settings.loadFilePhysically(filename: filename), content)
        try database.restoreFromRecentlyDeleted(inline.id)
        XCTAssertEqual(database.loadInlineAttachment(for: inline.id), content)
    }

    func testFailedBackupSaveKeepsExistingArchive() throws {
        let saved = workspace.appendingPathComponent("backup.zip")
        let original = Data("existing backup".utf8)
        try original.write(to: saved)
        let missing = workspace.appendingPathComponent("missing.zip")
        let service = BackupExportService()
        XCTAssertThrowsError(try service.saveArchive(from: missing, to: saved))
        XCTAssertEqual(try Data(contentsOf: saved), original)

        let replacement = workspace.appendingPathComponent("new.zip")
        let newData = Data("new backup".utf8)
        try newData.write(to: replacement)
        try service.saveArchive(from: replacement, to: saved)
        XCTAssertEqual(try Data(contentsOf: saved), newData)
    }

    func testStoredFileCopyUsesSnapshotAndKeepsOriginalFilename() throws {
        let original = workspace.appendingPathComponent("original.txt")
        let stored = workspace.appendingPathComponent("stored-by-id")
        let data = Data("stored version".utf8)
        try data.write(to: stored)
        let copied = try ClipPasteboard.fileURL(
            original: original, storedURL: stored, inlineData: { XCTFail("Expected the stored file"); return nil },
            temporaryDirectory: workspace
        )
        XCTAssertEqual(copied.lastPathComponent, original.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copied), data)
    }

    func testInlineCopiesWithSameFilenameDoNotOverwriteEachOther() throws {
        let original = workspace.appendingPathComponent("original.txt")
        let first = Data("first version".utf8)
        let second = Data("second version".utf8)
        let firstCopy = try ClipPasteboard.fileURL(original: original, storedURL: nil, inlineData: { first }, temporaryDirectory: workspace)
        let secondCopy = try ClipPasteboard.fileURL(original: original, storedURL: nil, inlineData: { second }, temporaryDirectory: workspace)
        XCTAssertNotEqual(firstCopy, secondCopy)
        XCTAssertEqual(try Data(contentsOf: firstCopy), first)
        XCTAssertEqual(try Data(contentsOf: secondCopy), second)
    }

    func testFileSizeUnitSwitchPreservesBytesAndPersistsPair() {
        let settings = SettingsStore(supportDirectory: workspace)
        settings.maxFileSize = 10.5
        let originalBytes = settings.getFileSizeLimitInBytes()
        settings.changeFileSizeUnit(to: .KB)
        XCTAssertEqual(settings.maxFileSize, 10_752)
        XCTAssertEqual(settings.getFileSizeLimitInBytes(), originalBytes)

        let reloaded = SettingsStore(supportDirectory: workspace)
        XCTAssertEqual(reloaded.fileSizeUnit, .KB)
        XCTAssertEqual(reloaded.getFileSizeLimitInBytes(), originalBytes)
        reloaded.changeFileSizeUnit(to: .MB)
        XCTAssertEqual(reloaded.maxFileSize, 10.5)
        reloaded.maxFileSize = Double.greatestFiniteMagnitude
        XCTAssertEqual(reloaded.getFileSizeLimitInBytes(), Int.max)
    }

    private func makeImport(at directory: URL, settings: URL? = nil, attachments: URL? = nil) -> BackupExportService.PreparedImport {
        BackupExportService.PreparedImport(
            archiveURL: directory.appendingPathComponent("archive.zip"),
            temporaryDirectoryURL: directory, payloadDirectoryURL: directory,
            databaseURL: directory.appendingPathComponent("clipster.db"), settingsURL: settings, attachmentsURL: attachments
        )
    }
}

private final class FailAttachmentRollbackFileManager: FileManager, @unchecked Sendable {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL.deletingLastPathComponent().lastPathComponent.hasPrefix("Clipster-Recovery-") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
