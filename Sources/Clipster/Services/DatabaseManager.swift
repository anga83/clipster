import Foundation
import SQLite3

/// Manages SQLite database operations for clipboard history storage
class DatabaseManager: @unchecked Sendable {
    private var db: OpaquePointer?
    private let dbURL: URL
    private let supportURL: URL
    private let debugLogger = DebugLogger.shared
    private let writeLock = NSRecursiveLock()

    enum BackupTransferError: LocalizedError {
        case databaseUnavailable
        case sqlite(String)
        case invalidSnapshot(String)
        case unsafeMove

        var errorDescription: String? {
            switch self {
            case .databaseUnavailable:
                return "The Clipster database is not available."
            case .sqlite(let message):
                return "SQLite operation failed: \(message)"
            case .invalidSnapshot(let message):
                return "The backup database is invalid: \(message)"
            case .unsafeMove:
                return "The clips could not be moved safely. The original rows were kept."
            }
        }
    }
    
    // Database schema version for future migrations
    static let currentSchemaVersion = 3
    
    init(supportDirectory: URL? = nil) {
        debugLogger.logFunctionEntry()
        
        // Get Application Support directory
        guard let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            fatalError("Could not find Application Support directory.")
        }
        
        self.supportURL = supportDirectory ?? appSupportURL.appendingPathComponent("Clipster")
        self.dbURL = supportURL.appendingPathComponent("clipster.db")
        
        debugLogger.logDatabaseOperation("Database path", details: dbURL.path)
        
        // Create support directory if needed
        if !FileManager.default.fileExists(atPath: supportURL.path) {
            debugLogger.logDatabaseOperation("Creating support directory", details: supportURL.path)
            do {
                try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true, attributes: nil)
                debugLogger.logDatabaseOperation("Support directory created successfully")
            } catch {
                debugLogger.logDatabaseOperation("Failed to create directory", details: error.localizedDescription)
                print("DatabaseManager: Failed to create directory: \(error)")
            }
        } else {
            debugLogger.logDatabaseOperation("Support directory already exists")
        }
        
        debugLogger.logDatabaseOperation("Opening database")
        openDatabase()
        guard let db else { return }
        do {
            try Self.validateSupportedSchema(in: db)
            try withWriteTransaction { try createTables() }
        } catch {
            // An older Clipster can still read compatible rows, but must not write a newer schema.
            sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
            print("DatabaseManager: Opened for reading only: \(error.localizedDescription)")
            return
        }
        sqlite3_exec(db, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        checkAndPerformMigration()
        
        debugLogger.logFunctionExit()
    }
    
    deinit {
        closeDatabase()
    }
    
    // MARK: - Database Connection
    
    private func openDatabase() {
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK {
            // Enable foreign keys
            sqlite3_exec(db, "PRAGMA foreign_keys = ON;", nil, nil, nil)
            
            // Wait briefly for write locks instead of failing immediately under concurrent access.
            sqlite3_busy_timeout(db, 3000)
            
        } else {
            print("DatabaseManager: Unable to open database, error: \(String(cString: sqlite3_errmsg(db)))")
            db = nil
        }
    }
    
    private func closeDatabase() {
        if sqlite3_close(db) == SQLITE_OK {
            print("DatabaseManager: Database closed successfully")
        } else {
            print("DatabaseManager: Error closing database")
        }
        db = nil
    }

    func hasStoredItems() -> Bool {
        guard let db else { return false }
        return rowCount(in: "clipboard_history", database: db) > 0
            || rowCount(in: "recently_deleted", database: db) > 0
    }

    func createSnapshot(at destinationURL: URL) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let db else { throw BackupTransferError.databaseUnavailable }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: destinationURL)

        var destination: OpaquePointer?
        let openResult = sqlite3_open_v2(
            destinationURL.path,
            &destination,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let destination else {
            let message = sqliteErrorMessage(from: destination)
            sqlite3_close(destination)
            throw BackupTransferError.sqlite(message)
        }
        defer { sqlite3_close(destination) }
        try copyDatabase(from: db, to: destination)
    }

    func replaceContents(from snapshotURL: URL, prepareSchema: Bool = true) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let db else { throw BackupTransferError.databaseUnavailable }
        var source: OpaquePointer?
        let openResult = sqlite3_open_v2(
            snapshotURL.path,
            &source,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let source else {
            let message = sqliteErrorMessage(from: source)
            sqlite3_close(source)
            throw BackupTransferError.invalidSnapshot(message)
        }
        defer { sqlite3_close(source) }

        if prepareSchema {
            try Self.validateSupportedSchema(in: source)
            try Self.validateClipTableColumns(in: source)
        }
        try copyDatabase(from: source, to: db)
        if prepareSchema { try withWriteTransaction { try createTables() } }
    }

    func mergeContents(from snapshotURL: URL) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let db else { throw BackupTransferError.databaseUnavailable }
        var attachStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "ATTACH DATABASE ? AS imported_backup;", -1, &attachStatement, nil) == SQLITE_OK else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: db))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(attachStatement, 1, snapshotURL.path, -1, transient)
        let attachResult = sqlite3_step(attachStatement)
        sqlite3_finalize(attachStatement)
        guard attachResult == SQLITE_DONE else {
            throw BackupTransferError.invalidSnapshot(sqliteErrorMessage(from: db))
        }

        defer { try? executeTransferSQL("DETACH DATABASE imported_backup;") }
        try withWriteTransaction {

            for table in ["clipboard_history", "recently_deleted"] {
                let targetColumns = tableColumns(table, schema: "main", database: db)
                let sourceColumns = tableColumns(table, schema: "imported_backup", database: db)
                if sourceColumns.isEmpty {
                    if table == "clipboard_history" {
                        throw BackupTransferError.invalidSnapshot("Missing table \(table).")
                    }
                    continue
                }

                let commonColumns = targetColumns.filter { sourceColumns.contains($0) }
                let unsupportedColumns = Set(sourceColumns).subtracting(targetColumns).subtracting(["created_at", "updated_at"])
                guard commonColumns.contains("id"), unsupportedColumns.isEmpty else {
                    throw BackupTransferError.invalidSnapshot("Table \(table) has incompatible columns.")
                }

                let columnList = commonColumns.map(quoteIdentifier).joined(separator: ", ")
                try executeTransferSQL("""
                    INSERT INTO main.\(table) (\(columnList))
                    SELECT \(columnList) FROM imported_backup.\(table) AS incoming
                    WHERE NOT EXISTS (SELECT 1 FROM main.clipboard_history WHERE id = incoming.id)
                      AND NOT EXISTS (SELECT 1 FROM main.recently_deleted WHERE id = incoming.id);
                    """)
            }
        }
    }

    func withExclusiveWrites<T>(_ operation: () throws -> T) rethrows -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        return try operation()
    }

    func validateSupportedSchemaForReplacement() throws {
        guard let db else { throw BackupTransferError.databaseUnavailable }
        try Self.validateSupportedSchema(in: db)
    }

    static func validateSupportedSchema(in database: OpaquePointer) throws {
        var statement: OpaquePointer?
        let lookup = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'schema_version';"
        guard sqlite3_prepare_v2(database, lookup, -1, &statement, nil) == SQLITE_OK else {
            throw BackupTransferError.invalidSnapshot("Could not check the schema version.")
        }
        let exists = sqlite3_step(statement)
        sqlite3_finalize(statement)
        if exists == SQLITE_DONE { return } // Backups predating schema version tracking.
        guard exists == SQLITE_ROW,
              sqlite3_prepare_v2(database, "SELECT MAX(version) FROM schema_version;", -1, &statement, nil) == SQLITE_OK else {
            throw BackupTransferError.invalidSnapshot("Could not read the schema version.")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw BackupTransferError.invalidSnapshot("Could not read the schema version.")
        }
        let version = sqlite3_column_int64(statement, 0)
        guard version <= Self.currentSchemaVersion else {
            throw BackupTransferError.invalidSnapshot("Schema version \(version) requires a newer Clipster version.")
        }
    }

    static func validateClipTableColumns(in database: OpaquePointer) throws {
        // Formatted content and source window titles are optional in older backups.
        let common = """
            id, content_type, content_text, content_url, source_app_bundle_id, source_app_name,
            attachment_data, attachment_filename, attachment_file_extension, attachment_uti, physical_filename
            """
        let checks = [
            ("clipboard_history", "timestamp, is_pinned"),
            ("recently_deleted", "original_timestamp, was_pinned, deleted_timestamp, attachment_deleted, attachment_deleted_timestamp")
        ]
        for (table, extraColumns) in checks {
            var statement: OpaquePointer?
            let sql = "SELECT \(common), \(extraColumns) FROM \(table) LIMIT 0;"
            let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
            sqlite3_finalize(statement)
            guard result == SQLITE_OK else {
                throw BackupTransferError.invalidSnapshot("Required columns are missing from \(table).")
            }
        }
    }

    private func withWriteTransaction<T>(_ operation: () throws -> T) throws -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        try executeTransferSQL("BEGIN IMMEDIATE;")
        do {
            let result = try operation()
            try executeTransferSQL("COMMIT;")
            return result
        } catch {
            try? executeTransferSQL("ROLLBACK;")
            throw error
        }
    }

    private func copyDatabase(from source: OpaquePointer, to destination: OpaquePointer) throws {
        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: destination))
        }

        var result: Int32
        var lockRetries = 0
        repeat {
            result = sqlite3_backup_step(backup, 256)
            if result == SQLITE_BUSY || result == SQLITE_LOCKED {
                lockRetries += 1
                if lockRetries >= 120 { break }
                sqlite3_sleep(25)
            }
        } while result == SQLITE_OK || result == SQLITE_BUSY || result == SQLITE_LOCKED

        let finishResult = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finishResult == SQLITE_OK else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: destination))
        }
    }

    private func executeTransferSQL(_ sql: String) throws {
        guard let db else { throw BackupTransferError.databaseUnavailable }
        var errorMessage: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? sqliteErrorMessage(from: db)
            sqlite3_free(errorMessage)
            throw BackupTransferError.sqlite(message)
        }
        sqlite3_free(errorMessage)
    }

    private func tableColumns(_ table: String, schema: String, database: OpaquePointer) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA \(schema).table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(statement) }

        var columns: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) {
                columns.append(String(cString: name))
            }
        }
        return columns
    }

    private func quoteIdentifier(_ identifier: String) -> String {
        "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func rowCount(in table: String, database: OpaquePointer) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT COUNT(*) FROM \(table);", -1, &statement, nil) == SQLITE_OK else {
            return 0
        }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    private func sqliteErrorMessage(from database: OpaquePointer?) -> String {
        guard let database else { return "Unknown SQLite error." }
        return String(cString: sqlite3_errmsg(database))
    }
    
    // MARK: - Table Creation
    
    private func createTables() throws {
        try createMainHistoryTable()
        try createRecentlyDeletedTable()
        try createSchemaVersionTable()
    }
    
    private func createMainHistoryTable() throws {
        let createTableSQL = """
        CREATE TABLE IF NOT EXISTS clipboard_history (
            id TEXT PRIMARY KEY,
            content_type INTEGER NOT NULL,
            content_text TEXT,
            content_url TEXT,
            timestamp REAL NOT NULL,
            source_app_bundle_id TEXT,
            source_app_name TEXT,
            source_window_title TEXT,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            attachment_data BLOB,
            attachment_filename TEXT,
            attachment_file_extension TEXT,
            attachment_uti TEXT,
            physical_filename TEXT,
            formatted_content BLOB,
            created_at REAL NOT NULL DEFAULT (julianday('now')),
            updated_at REAL NOT NULL DEFAULT (julianday('now'))
        );
        """
        
        try executeTransferSQL(createTableSQL)
        try ensureColumn("formatted_content", in: "clipboard_history", definition: "BLOB")
        try ensureColumn("source_window_title", in: "clipboard_history", definition: "TEXT")
        
        // Create indices for better performance
        try executeTransferSQL("CREATE INDEX IF NOT EXISTS idx_timestamp ON clipboard_history(timestamp DESC);")
        try executeTransferSQL("CREATE INDEX IF NOT EXISTS idx_pinned ON clipboard_history(is_pinned);")
        try executeTransferSQL("CREATE INDEX IF NOT EXISTS idx_source_app ON clipboard_history(source_app_name);")
    }
    
    private func createRecentlyDeletedTable() throws {
        let createTableSQL = """
        CREATE TABLE IF NOT EXISTS recently_deleted (
            id TEXT PRIMARY KEY,
            content_type INTEGER NOT NULL,
            content_text TEXT,
            content_url TEXT,
            original_timestamp REAL NOT NULL,
            deleted_timestamp REAL NOT NULL DEFAULT (julianday('now')),
            source_app_bundle_id TEXT,
            source_app_name TEXT,
            source_window_title TEXT,
            was_pinned INTEGER NOT NULL DEFAULT 0,
            attachment_data BLOB,
            attachment_filename TEXT,
            attachment_file_extension TEXT,
            attachment_uti TEXT,
            physical_filename TEXT,
            formatted_content BLOB,
            attachment_deleted INTEGER NOT NULL DEFAULT 0,
            attachment_deleted_timestamp REAL
        );
        """
        
        try executeTransferSQL(createTableSQL)
        try ensureColumn("formatted_content", in: "recently_deleted", definition: "BLOB")
        try ensureColumn("source_window_title", in: "recently_deleted", definition: "TEXT")
        
        // Create indices
        try executeTransferSQL("CREATE INDEX IF NOT EXISTS idx_deleted_timestamp ON recently_deleted(deleted_timestamp DESC);")
        try executeTransferSQL("CREATE INDEX IF NOT EXISTS idx_attachment_cleanup ON recently_deleted(attachment_deleted, attachment_deleted_timestamp);")
    }
    
    private func createSchemaVersionTable() throws {
        let createTableSQL = """
        CREATE TABLE IF NOT EXISTS schema_version (
            version INTEGER PRIMARY KEY
        );
        """
        
        try executeTransferSQL(createTableSQL)
        
        try executeTransferSQL("INSERT OR IGNORE INTO schema_version (version) VALUES (\(Self.currentSchemaVersion));")
    }


    private func ensureColumn(_ column: String, in table: String, definition: String) throws {
        var statement: OpaquePointer?
        var exists = false
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 1), String(cString: name) == column {
                    exists = true
                    break
                }
            }
        }
        sqlite3_finalize(statement)
        if !exists {
            try executeTransferSQL("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
        }
    }
    
    // MARK: - Migration
    
    private func checkAndPerformMigration() {
        let legacyJSONURL = supportURL.appendingPathComponent("history.json")
        let markerURL = supportURL.appendingPathComponent(".migration_completed")
        guard FileManager.default.fileExists(atPath: legacyJSONURL.path),
              !FileManager.default.fileExists(atPath: markerURL.path) else { return }

        do {
            let legacyItems = try JSONDecoder().decode([ClipboardItem].self, from: Data(contentsOf: legacyJSONURL))
            try withWriteTransaction {
                for item in legacyItems {
                    try writeClipboardItem(item, migrating: true)
                }
            }
            // Keep the original JSON available for recovery, including after a retry.
            try Data().write(to: markerURL, options: .atomic)
        } catch {
            print("DatabaseManager: Legacy migration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - CRUD Operations
    
    // Helper method for safe string binding with SQLITE_TRANSIENT
    @discardableResult
    private func bindString(_ statement: OpaquePointer?, _ string: String?, at index: Int32) -> Int32 {
        if let string = string {
            let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            return sqlite3_bind_text(statement, index, string, -1, SQLITE_TRANSIENT)
        } else {
            return sqlite3_bind_null(statement, index)
        }
    }

    private func bindBlob(_ statement: OpaquePointer?, _ data: Data?, at index: Int32) -> Int32 {
        guard let data else { return sqlite3_bind_null(statement, index) }
        guard let size = Int32(exactly: data.count) else { return SQLITE_TOOBIG }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if data.isEmpty {
            var empty: UInt8 = 0
            return withUnsafePointer(to: &empty) { sqlite3_bind_blob(statement, index, $0, 0, transient) }
        }
        return data.withUnsafeBytes {
            sqlite3_bind_blob(statement, index, $0.baseAddress, size, transient)
        }
    }

    func insertClipboardItem(_ item: ClipboardItem) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try writeClipboardItem(item, migrating: false)
    }

    private func writeClipboardItem(_ item: ClipboardItem, migrating: Bool) throws {
        guard let db else { throw BackupTransferError.databaseUnavailable }
        let sql = """
            INSERT INTO clipboard_history
            (id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
             is_pinned, attachment_data, attachment_filename, attachment_file_extension, attachment_uti,
             physical_filename, formatted_content, source_window_title)
            SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
            """ + (migrating ? """
             WHERE NOT EXISTS (SELECT 1 FROM recently_deleted WHERE id = ?1)
             ON CONFLICT(id) DO NOTHING;
            """ : ";")

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: db))
        }
        defer { sqlite3_finalize(statement) }

        let contentType: Int32
        let text: String?
        let url: String?
        switch item.content {
        case .text(let value): contentType = 0; text = value; url = nil
        case .fileURL(let value): contentType = 1; text = nil; url = value.absoluteString
        }
        let bindResults = [
            bindString(statement, item.id.uuidString, at: 1),
            sqlite3_bind_int(statement, 2, contentType),
            bindString(statement, text, at: 3),
            bindString(statement, url, at: 4),
            sqlite3_bind_double(statement, 5, item.timestamp.timeIntervalSince1970),
            bindString(statement, item.sourceAppBundleIdentifier, at: 6),
            bindString(statement, item.sourceAppName, at: 7),
            sqlite3_bind_int(statement, 8, item.isPinned ? 1 : 0),
            bindBlob(statement, item.attachmentData, at: 9),
            bindString(statement, item.attachmentFilename, at: 10),
            bindString(statement, item.attachmentFileExtension, at: 11),
            bindString(statement, item.attachmentUTI, at: 12),
            bindString(statement, item.physicalFileName, at: 13),
            bindBlob(statement, item.formattedContent, at: 14),
            bindString(statement, item.sourceWindowTitle, at: 15)
        ]
        guard bindResults.allSatisfy({ $0 == SQLITE_OK }), sqlite3_step(statement) == SQLITE_DONE,
              migrating || sqlite3_changes(db) == 1 else {
            throw BackupTransferError.sqlite("Could not save clip \(item.id.uuidString).")
        }
    }

    func loadAllClipboardItems(includeBlobs: Bool = false, limit: Int? = nil, offset: Int? = nil) -> [ClipboardItem] {
        debugLogger.logFunctionEntry()
        debugLogger.logDatabaseOperation("Loading all clipboard items from database")
        
        // Prefer a lightweight query without BLOBs for performance unless explicitly requested
        let selectSQL: String
        func limitOffsetClause(limit: Int?, offset: Int?) -> String {
            var clause = ""
            if let l = limit { clause += " LIMIT \(l)" }
            if let o = offset { clause += clause.isEmpty ? " LIMIT -1 OFFSET \(o)" : " OFFSET \(o)" }
            return clause
        }

        if includeBlobs {
            selectSQL = """
            SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
                   is_pinned, attachment_data, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
            FROM clipboard_history 
            ORDER BY timestamp DESC, id DESC
            """.appending(limitOffsetClause(limit: limit, offset: offset)).appending(";")
        } else {
            selectSQL = """
            SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
                   is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
            FROM clipboard_history 
            ORDER BY timestamp DESC, id DESC
            """.appending(limitOffsetClause(limit: limit, offset: offset)).appending(";")
        }
        
        debugLogger.logDatabaseOperation("Prepared SELECT statement", details: selectSQL)
        
        var items: [ClipboardItem] = []
        var statement: OpaquePointer?
        
        debugLogger.logDatabaseOperation("Preparing SQLite statement")
        
        if sqlite3_prepare_v2(db, selectSQL, -1, &statement, nil) == SQLITE_OK {
            debugLogger.logDatabaseOperation("Statement prepared successfully, executing query")
            
            var rowCount = 0
            while sqlite3_step(statement) == SQLITE_ROW {
                rowCount += 1
                debugLogger.logDatabaseOperation("Processing row \(rowCount)")
                
                if includeBlobs {
                    if let item = createClipboardItemFromRow(statement: statement) {
                        items.append(item)
                        debugLogger.logDatabaseOperation("Successfully created ClipboardItem", details: "ID: \(item.id)")
                    } else {
                        debugLogger.logDatabaseOperation("Failed to create ClipboardItem from row \(rowCount)")
                    }
                } else if let item = createClipboardItemFromRowLight(statement: statement) {
                    items.append(item)
                    debugLogger.logDatabaseOperation("Successfully created ClipboardItem", details: "ID: \(item.id)")
                } else {
                    debugLogger.logDatabaseOperation("Failed to create ClipboardItem from row \(rowCount)")
                }
            }
            
            debugLogger.logDatabaseOperation("Query complete", details: "Processed \(rowCount) rows, created \(items.count) items")
        } else {
            let error = String(cString: sqlite3_errmsg(db))
            debugLogger.logDatabaseOperation("Failed to prepare select statement", details: "Error: \(error)")
            print("DatabaseManager: Failed to prepare select statement")
        }
        
        sqlite3_finalize(statement)
        
        debugLogger.logDatabaseOperation("Returning \(items.count) items")
        debugLogger.logFunctionExit()
        return items
    }

    // Lightweight row decoder that intentionally does NOT read attachment_data BLOBs.
    // Column order for the lightweight SELECT:
    // 0:id, 1:content_type, 2:content_text, 3:content_url, 4:timestamp, 5:source_app_bundle_id,
    // 6:source_app_name, 7:is_pinned, 8:attachment_filename, 9:attachment_file_extension,
    // 10:attachment_uti, 11:physical_filename, 12:formatted_content, 13:source_window_title
    private func createClipboardItemFromRowLight(statement: OpaquePointer?) -> ClipboardItem? {
        guard let statement = statement else { return nil }
        guard let idCString = sqlite3_column_text(statement, 0), let uuid = UUID(uuidString: String(cString: idCString)) else {
            return nil
        }

        let contentType = sqlite3_column_int(statement, 1)
        let content: ClipboardContent
        if contentType == 0 {
            guard let textCString = sqlite3_column_text(statement, 2) else { return nil }
            content = .text(String(cString: textCString))
        } else {
            guard let urlCString = sqlite3_column_text(statement, 3), let url = URL(string: String(cString: urlCString)) else { return nil }
            content = .fileURL(url)
        }

        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
        let bundleId: String? = {
            guard let c = sqlite3_column_text(statement, 5) else { return nil }
            return String(cString: c)
        }()
        let appName: String? = {
            guard let c = sqlite3_column_text(statement, 6) else { return nil }
            return String(cString: c)
        }()
        let windowTitle: String? = {
            guard let c = sqlite3_column_text(statement, 13) else { return nil }
            return String(cString: c)
        }()
        let isPinned = sqlite3_column_int(statement, 7) == 1

        // Intentionally do not read attachment_data; set to nil for lightweight load
        let attachmentFilename: String? = {
            guard let c = sqlite3_column_text(statement, 8) else { return nil }
            return String(cString: c)
        }()
        let attachmentFileExtension: String? = {
            guard let c = sqlite3_column_text(statement, 9) else { return nil }
            return String(cString: c)
        }()
        let attachmentUTI: String? = {
            guard let c = sqlite3_column_text(statement, 10) else { return nil }
            return String(cString: c)
        }()
        let physicalFileName: String? = {
            guard let c = sqlite3_column_text(statement, 11) else { return nil }
            return String(cString: c)
        }()
        let formattedContent: Data? = {
            guard let blob = sqlite3_column_blob(statement, 12) else { return nil }
            return Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 12)))
        }()

        return ClipboardItem(
            id: uuid,
            content: content,
            timestamp: timestamp,
            isPinned: isPinned,
            sourceAppBundleIdentifier: bundleId,
            sourceAppName: appName,
            sourceWindowTitle: windowTitle,
            attachmentData: nil,
            isSymlinked: false,
            physicalFileName: physicalFileName,
            hasInlineAttachment: (physicalFileName == nil && (attachmentFilename != nil || attachmentUTI != nil)),
            attachmentFilename: attachmentFilename,
            attachmentFileExtension: attachmentFileExtension,
            attachmentUTI: attachmentUTI,
            formattedContent: formattedContent
        )
    }

    // MARK: - Counts and targeted loads (lightweight)

    func countAllClipboardItems() -> Int {
        let sql = "SELECT COUNT(*) FROM clipboard_history;"
        var statement: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW {
                count = Int(sqlite3_column_int(statement, 0))
            }
        }
        sqlite3_finalize(statement)
        return count
    }

    func loadPinnedItems() -> [ClipboardItem] {
        let sql = """
        SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
               is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
        FROM clipboard_history
        WHERE is_pinned = 1
        ORDER BY timestamp DESC;
        """
        var items: [ClipboardItem] = []
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let item = createClipboardItemFromRowLight(statement: statement) {
                    items.append(item)
                }
            }
        }
        sqlite3_finalize(statement)
        return items
    }

    func loadRecentUnpinnedItems(limit: Int) -> [ClipboardItem] {
        let sql = """
        SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
               is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
        FROM clipboard_history
        WHERE is_pinned = 0
        ORDER BY timestamp DESC
        LIMIT \(limit);
        """
        var items: [ClipboardItem] = []
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let item = createClipboardItemFromRowLight(statement: statement) {
                    items.append(item)
                }
            }
        }
        sqlite3_finalize(statement)
        return items
    }

    /// Loads a bounded, chronological window around an item without loading the full history.
    func loadTimelineWindow(around itemId: UUID, radius: Int = 100) -> [ClipboardItem] {
        let itemID = itemId.uuidString
        let rankSQL = """
        SELECT timestamp FROM clipboard_history WHERE id = ?;
        """
        var rankStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, rankSQL, -1, &rankStatement, nil) == SQLITE_OK else { return [] }
        bindString(rankStatement, itemID, at: 1)
        guard sqlite3_step(rankStatement) == SQLITE_ROW else {
            sqlite3_finalize(rankStatement)
            return []
        }
        let timestamp = sqlite3_column_double(rankStatement, 0)
        sqlite3_finalize(rankStatement)

        let indexSQL = """
        SELECT COUNT(*) FROM clipboard_history
        WHERE timestamp > ? OR (timestamp = ? AND id > ?);
        """
        var indexStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, indexSQL, -1, &indexStatement, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_double(indexStatement, 1, timestamp)
        sqlite3_bind_double(indexStatement, 2, timestamp)
        bindString(indexStatement, itemID, at: 3)
        let offset = sqlite3_step(indexStatement) == SQLITE_ROW
            ? max(0, Int(sqlite3_column_int64(indexStatement, 0)) - max(0, radius))
            : 0
        sqlite3_finalize(indexStatement)

        return loadAllClipboardItems(limit: max(1, radius) * 2 + 1, offset: offset)
    }

    /// Loads the next page in newest-first timeline order from a cursor item.
    func loadTimelinePage(olderThan cursor: ClipboardItem?, limit: Int = 100) -> [ClipboardItem] {
        loadTimelinePage(from: cursor, older: true, limit: limit)
    }

    func loadTimelinePage(newerThan cursor: ClipboardItem?, limit: Int = 100) -> [ClipboardItem] {
        loadTimelinePage(from: cursor, older: false, limit: limit)
    }

    private func loadTimelinePage(from cursor: ClipboardItem?, older: Bool, limit: Int) -> [ClipboardItem] {
        let safeLimit = max(1, min(500, limit))
        let columns = """
        id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
        is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
        """
        var sql = "SELECT \(columns) FROM clipboard_history"
        if cursor != nil {
            let comparator = older ? "<" : ">"
            sql += " WHERE timestamp \(comparator) ? OR (timestamp = ? AND id \(comparator) ?)"
        }
        sql += older
            ? " ORDER BY timestamp DESC, id DESC LIMIT \(safeLimit);"
            : " ORDER BY timestamp ASC, id ASC LIMIT \(safeLimit);"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        if let cursor {
            let timestamp = cursor.timestamp.timeIntervalSince1970
            sqlite3_bind_double(statement, 1, timestamp)
            sqlite3_bind_double(statement, 2, timestamp)
            bindString(statement, cursor.id.uuidString, at: 3)
        }

        var items: [ClipboardItem] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let item = createClipboardItemFromRowLight(statement: statement) { items.append(item) }
        }
        sqlite3_finalize(statement)
        return older ? items : items.reversed()
    }

    func searchClipboardItems(query: String, sourceAppName: String? = nil, limit: Int = 1000) -> [ClipboardItem] {
        // Use case-insensitive match on text/url and optional source app filter
        var sql = """
        SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
               is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
        FROM clipboard_history
        WHERE (content_text LIKE ? ESCAPE '\\' OR content_url LIKE ? ESCAPE '\\')
        """
        if sourceAppName != nil {
            sql += " AND source_app_name = ?"
        }
        sql += " ORDER BY timestamp DESC LIMIT \(limit);"

        var statement: OpaquePointer?
        var items: [ClipboardItem] = []
        let pattern = "%\(escapeLike(query))%"

        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            bindString(statement, pattern, at: 1)
            bindString(statement, pattern, at: 2)
            if let app = sourceAppName {
                bindString(statement, app, at: 3)
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                if let item = createClipboardItemFromRowLight(statement: statement) { items.append(item) }
            }
        }
        sqlite3_finalize(statement)
        return items
    }

    func loadFilterMetadata() -> (appNames: [String], oldestDate: Date?, newestDate: Date?) {
        var appNames: [String] = []
        var appStatement: OpaquePointer?
        let appsSQL = """
        SELECT DISTINCT source_app_name
        FROM clipboard_history
        WHERE source_app_name IS NOT NULL AND source_app_name != ''
        ORDER BY source_app_name COLLATE NOCASE ASC;
        """

        if sqlite3_prepare_v2(db, appsSQL, -1, &appStatement, nil) == SQLITE_OK {
            while sqlite3_step(appStatement) == SQLITE_ROW {
                if let appNameCString = sqlite3_column_text(appStatement, 0) {
                    appNames.append(String(cString: appNameCString))
                }
            }
        }
        sqlite3_finalize(appStatement)

        var oldestDate: Date?
        var newestDate: Date?
        var rangeStatement: OpaquePointer?
        let rangeSQL = "SELECT MIN(timestamp), MAX(timestamp) FROM clipboard_history;"
        if sqlite3_prepare_v2(db, rangeSQL, -1, &rangeStatement, nil) == SQLITE_OK,
           sqlite3_step(rangeStatement) == SQLITE_ROW {
            if sqlite3_column_type(rangeStatement, 0) != SQLITE_NULL {
                oldestDate = Date(timeIntervalSince1970: sqlite3_column_double(rangeStatement, 0))
            }
            if sqlite3_column_type(rangeStatement, 1) != SQLITE_NULL {
                newestDate = Date(timeIntervalSince1970: sqlite3_column_double(rangeStatement, 1))
            }
        }
        sqlite3_finalize(rangeStatement)

        return (appNames: appNames, oldestDate: oldestDate, newestDate: newestDate)
    }

    func queryClipboardItems(
        searchText: String,
        sourceAppNames: [String],
        pinnedOnly: Bool,
        startDate: Date?,
        endDate: Date?,
        minTextLength: Int?,
        maxTextLength: Int?,
        cancellation: SearchCancellation? = nil
    ) -> [ClipboardItem] {
        var readDB: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &readDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = readDB else {
            sqlite3_close(readDB)
            return []
        }
        defer { sqlite3_close(db) }
        if let cancellation {
            sqlite3_progress_handler(db, 1000, { pointer in
                guard let pointer else { return 0 }
                return Unmanaged<SearchCancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled ? 1 : 0
            }, Unmanaged.passUnretained(cancellation).toOpaque())
        }
        enum QueryParameter {
            case text(String)
            case int(Int)
            case double(Double)
        }

        var sql = """
        SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name,
               is_pinned, attachment_filename, attachment_file_extension, attachment_uti, physical_filename, formatted_content, source_window_title
        FROM clipboard_history
        """

        var whereClauses: [String] = []
        var parameters: [QueryParameter] = []

        if !searchText.isEmpty {
            whereClauses.append("(content_text LIKE ? ESCAPE '\\' OR content_url LIKE ? ESCAPE '\\')")
            let pattern = "%\(escapeLike(searchText))%"
            parameters.append(.text(pattern))
            parameters.append(.text(pattern))
        }

        if !sourceAppNames.isEmpty {
            let placeholders = Array(repeating: "?", count: sourceAppNames.count).joined(separator: ", ")
            whereClauses.append("source_app_name IN (\(placeholders))")
            for appName in sourceAppNames.sorted() {
                parameters.append(.text(appName))
            }
        }

        if pinnedOnly {
            whereClauses.append("is_pinned = 1")
        }

        if let startDate {
            whereClauses.append("timestamp >= ?")
            parameters.append(.double(startDate.timeIntervalSince1970))
        }

        if let endDate {
            whereClauses.append("timestamp <= ?")
            parameters.append(.double(endDate.timeIntervalSince1970))
        }

        let hasTextLengthFilter = minTextLength != nil || maxTextLength != nil
        if hasTextLengthFilter {
            whereClauses.append("content_type = 0")
        }

        if let minTextLength {
            whereClauses.append("LENGTH(COALESCE(content_text, '')) >= ?")
            parameters.append(.int(max(0, minTextLength)))
        }

        if let maxTextLength {
            whereClauses.append("LENGTH(COALESCE(content_text, '')) <= ?")
            parameters.append(.int(max(0, maxTextLength)))
        }

        if !whereClauses.isEmpty {
            sql += " WHERE " + whereClauses.joined(separator: " AND ")
        }

        sql += " ORDER BY timestamp DESC;"

        var items: [ClipboardItem] = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            print("DatabaseManager: queryClipboardItems prepare failed: \(errorMessage)")
            sqlite3_finalize(statement)
            return []
        }

        for (index, parameter) in parameters.enumerated() {
            let parameterIndex = Int32(index + 1)
            switch parameter {
            case .text(let value):
                bindString(statement, value, at: parameterIndex)
            case .int(let value):
                sqlite3_bind_int64(statement, parameterIndex, Int64(value))
            case .double(let value):
                sqlite3_bind_double(statement, parameterIndex, value)
            }
        }

        while cancellation?.isCancelled != true && sqlite3_step(statement) == SQLITE_ROW {
            if let item = createClipboardItemFromRowLight(statement: statement) {
                items.append(item)
            }
        }

        sqlite3_finalize(statement)
        return items
    }

    private func escapeLike(_ s: String) -> String {
        // Escape %, _ and \ for LIKE ESCAPE '\'
        var out = ""
        for ch in s {
            if ch == "%" || ch == "_" || ch == "\\" { out.append("\\") }
            out.append(ch)
        }
        return out
    }
    
    func archiveItems(withIDs ids: Set<UUID>) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        return try moveClipboardRows(toArchive: true, predicates: ids.map { "id = '\($0.uuidString)'" })
    }

    private func moveClipboardRows(toArchive: Bool, predicates: [String]) throws -> Int {
        try withWriteTransaction {
            guard let db else { throw BackupTransferError.databaseUnavailable }
            let source = toArchive ? "clipboard_history" : "recently_deleted"
            let destination = toArchive ? "recently_deleted" : "clipboard_history"
            let archiveNames = ["timestamp": "original_timestamp", "is_pinned": "was_pinned"]
            let historyNames = ["original_timestamp": "timestamp", "was_pinned": "is_pinned"]
            let sourceMetadata: Set<String> = toArchive
                ? ["created_at", "updated_at"]
                : ["deleted_timestamp", "attachment_deleted", "attachment_deleted_timestamp"]
            let allSourceColumns = tableColumns(source, schema: "main", database: db)
            let sourceColumns = allSourceColumns.filter { !sourceMetadata.contains($0) }
            let destinationColumns = Set(tableColumns(destination, schema: "main", database: db))
            let names = toArchive ? archiveNames : historyNames
            let mappedColumns = sourceColumns.map { names[$0] ?? $0 }
            guard sourceColumns.contains("id"), Set(mappedColumns).isSubset(of: destinationColumns) else {
                throw BackupTransferError.unsafeMove
            }

            let destinationList = mappedColumns.map(quoteIdentifier).joined(separator: ", ")
            let sourceList = sourceColumns.map { column in
                let identifier = quoteIdentifier(column)
                if !toArchive, allSourceColumns.contains("attachment_deleted"),
                   column == "attachment_data" || column == "physical_filename" {
                    return "CASE WHEN attachment_deleted = 1 THEN NULL ELSE \(identifier) END"
                }
                return identifier
            }.joined(separator: ", ")
            var moved = 0
            for predicate in predicates {
                let expected = try countRows("SELECT COUNT(*) FROM \(source) WHERE \(predicate);")
                guard expected > 0 else { continue }
                try executeTransferSQL("""
                    INSERT INTO \(destination) (\(destinationList))
                    SELECT \(sourceList) FROM \(source) WHERE \(predicate);
                    """)
                guard sqlite3_changes(db) == expected else { throw BackupTransferError.unsafeMove }
                try executeTransferSQL("DELETE FROM \(source) WHERE \(predicate);")
                guard sqlite3_changes(db) == expected else { throw BackupTransferError.unsafeMove }
                moved += Int(expected)
            }
            return moved
        }
    }

    private func countRows(_ sql: String) throws -> Int32 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: db))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw BackupTransferError.sqlite(sqliteErrorMessage(from: db))
        }
        return sqlite3_column_int(statement, 0)
    }

    func loadRecentlyDeletedItems() -> [ClipboardItem] {
        debugLogger.logFunctionEntry()
        debugLogger.logDatabaseOperation("Starting loadRecentlyDeletedItems")
        
        let selectSQL = """
        SELECT id, content_type, content_text, content_url, original_timestamp, source_app_bundle_id, source_app_name,
               was_pinned, attachment_data, attachment_filename, attachment_file_extension, attachment_uti, 
               physical_filename, attachment_deleted, deleted_timestamp, formatted_content, source_window_title
        FROM recently_deleted 
        ORDER BY deleted_timestamp DESC;
        """
        
        debugLogger.logDatabaseOperation("SQL Query prepared", details: selectSQL)
        
        var items: [ClipboardItem] = []
        var statement: OpaquePointer?
        
        debugLogger.logDatabaseOperation("Preparing SQLite statement")
        
        guard db != nil else {
            debugLogger.logCrashPrevention("Database connection is nil!")
            return []
        }
        
        if sqlite3_prepare_v2(db, selectSQL, -1, &statement, nil) == SQLITE_OK {
            debugLogger.logDatabaseOperation("SQLite statement prepared successfully")
            
            var rowCount = 0
            while sqlite3_step(statement) == SQLITE_ROW {
                rowCount += 1
                debugLogger.logDatabaseOperation("Processing row \(rowCount)")
                
                if let item = createClipboardItemFromDeletedRow(statement: statement) {
                    items.append(item)
                    debugLogger.logDatabaseOperation("Successfully created item from row \(rowCount)", details: "ID: \(item.id)")
                } else {
                    debugLogger.logError(NSError(domain: "DatabaseManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create item from row"]), context: "loadRecentlyDeletedItems row \(rowCount)")
                }
            }
            
            debugLogger.logDatabaseOperation("Processed \(rowCount) rows, created \(items.count) items")
        } else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            debugLogger.logError(NSError(domain: "SQLite", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: errorMessage]), context: "loadRecentlyDeletedItems prepare")
            debugLogger.logCrashPrevention("SQLite prepare failed, returning empty array")
        }
        
        sqlite3_finalize(statement)
        debugLogger.logDatabaseOperation("Statement finalized")
        
        debugLogger.logFunctionExit()
        debugLogger.logDatabaseOperation("loadRecentlyDeletedItems completed", details: "Returning \(items.count) items")
        
        return items
    }
    
    func restoreFromRecentlyDeleted(_ itemId: UUID) throws {
        _ = try moveClipboardRows(toArchive: false, predicates: ["id = '\(itemId.uuidString)'"])
    }

    func permanentlyDeleteFromArchive(_ itemId: UUID, settingsStore: SettingsStore) throws {
        try deleteArchivedRows(where: "id = '\(itemId.uuidString)'", settingsStore: settingsStore)
    }

    func getArchivedItems() -> [ClipboardItem] {
        loadRecentlyDeletedItems()
    }

    func getRecentlyDeletedItem(_ itemId: UUID) -> ClipboardItem? {
        let selectSQL = """
        SELECT id, content_type, content_text, content_url, original_timestamp, source_app_bundle_id, source_app_name,
               was_pinned, attachment_data, attachment_filename, attachment_file_extension, attachment_uti, 
               physical_filename, attachment_deleted, deleted_timestamp, formatted_content, source_window_title
        FROM recently_deleted 
        WHERE id = ? LIMIT 1;
        """
        
        var statement: OpaquePointer?
        var item: ClipboardItem?
        
        if sqlite3_prepare_v2(db, selectSQL, -1, &statement, nil) == SQLITE_OK {
            bindString(statement, itemId.uuidString, at: 1)
            
            if sqlite3_step(statement) == SQLITE_ROW {
                item = createClipboardItemFromDeletedRow(statement: statement)
            }
        }
        
        sqlite3_finalize(statement)
        return item
    }
    
    func cleanupOldArchivedItems(textRetentionDays: Int, attachmentRetentionDays: Int, settingsStore: SettingsStore) throws {
        var conditions: [String] = []
        if textRetentionDays > 0 {
            conditions.append("(content_type = 0 AND \(archiveAgeCondition(days: textRetentionDays)))")
        }
        if attachmentRetentionDays > 0 {
            conditions.append("((content_type = 1 OR attachment_data IS NOT NULL) AND \(archiveAgeCondition(days: attachmentRetentionDays)))")
        }
        guard !conditions.isEmpty else { return }
        try deleteArchivedRows(where: conditions.joined(separator: " OR "), settingsStore: settingsStore)
    }

    private func archiveAgeCondition(days: Int) -> String {
        let unixCutoff = Date().timeIntervalSince1970 - Double(days) * 86_400
        let julianCutoff = 2_440_587.5 + unixCutoff / 86_400
        // Current databases use Julian days. Also accept Unix timestamps from older or imported databases.
        return """
            ((deleted_timestamp BETWEEN 2_400_000 AND 2_600_000 AND deleted_timestamp < \(julianCutoff))
              OR (deleted_timestamp > 2_600_000 AND deleted_timestamp < \(unixCutoff)))
            """
    }

    private func deleteArchivedRows(where predicate: String, settingsStore: SettingsStore) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let filenames = try withWriteTransaction {
            var statement: OpaquePointer?
            let sql = "SELECT DISTINCT physical_filename FROM recently_deleted WHERE physical_filename IS NOT NULL AND (\(predicate));"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw BackupTransferError.sqlite(sqliteErrorMessage(from: db))
            }
            var names: [String] = []
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 0) { names.append(String(cString: name)) }
                result = sqlite3_step(statement)
            }
            sqlite3_finalize(statement)
            guard result == SQLITE_DONE else { throw BackupTransferError.sqlite(sqliteErrorMessage(from: db)) }
            try executeTransferSQL("DELETE FROM recently_deleted WHERE \(predicate);")
            return names
        }

        for filename in filenames where !physicalAttachmentIsReferenced(filename) {
            settingsStore.deletePhysicalFile(filename: filename)
        }
    }

    private func physicalAttachmentIsReferenced(_ filename: String) -> Bool {
        let sql = """
            SELECT 1 FROM clipboard_history WHERE physical_filename = ? COLLATE NOCASE
            UNION ALL
            SELECT 1 FROM recently_deleted WHERE physical_filename = ? COLLATE NOCASE
            LIMIT 1;
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return true }
        defer { sqlite3_finalize(statement) }
        guard bindString(statement, filename, at: 1) == SQLITE_OK,
              bindString(statement, filename, at: 2) == SQLITE_OK else { return true }
        // Keep the file if the check itself fails.
        return sqlite3_step(statement) != SQLITE_DONE
    }

    func loadInlineAttachment(for id: UUID) -> Data? {
        var statement: OpaquePointer?
        let sql = "SELECT attachment_data FROM clipboard_history WHERE id = ? AND attachment_data IS NOT NULL;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bindString(statement, id.uuidString, at: 1) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let size = Int(sqlite3_column_bytes(statement, 0))
        guard size > 0 else { return Data() }
        guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return Data(bytes: bytes, count: size)
    }

    // MARK: - Helper Methods
    
    private func executeSQL(_ sql: String, errorMessage: String) {
        if db == nil {
            print("DatabaseManager: ERROR - db is nil when trying to execute SQL!")
            return
        }
        
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            print("DatabaseManager: \(errorMessage): \(String(cString: sqlite3_errmsg(db)))")
        }
    }
    
    private func createClipboardItemFromRow(statement: OpaquePointer?) -> ClipboardItem? {
        debugLogger.logFunctionEntry()
        
        guard let statement = statement else { 
            debugLogger.log("Statement is nil", level: .error)
            debugLogger.logFunctionExit()
            return nil 
        }
        
        // Safely read UUID string
        guard let idCString = sqlite3_column_text(statement, 0) else {
            debugLogger.log("Failed to read ID from database - null pointer", level: .error)
            debugLogger.logFunctionExit()
            return nil
        }
        
        let idString = String(cString: idCString)
        debugLogger.log("Raw ID string from database: '\(idString)'", level: .debug)
        
        guard let uuid = UUID(uuidString: idString) else { 
            debugLogger.log("Failed to convert '\(idString)' to UUID", level: .error)
            debugLogger.logFunctionExit()
            return nil 
        }
        
        debugLogger.log("Successfully parsed UUID: \(uuid)", level: .debug)
        
        let contentType = sqlite3_column_int(statement, 1)
        debugLogger.log("Content type: \(contentType)", level: .debug)
        
        let content: ClipboardContent
        
        if contentType == 0 { // text
            guard let textCString = sqlite3_column_text(statement, 2) else {
                debugLogger.log("Failed to read text content - null pointer", level: .error)
                debugLogger.logFunctionExit()
                return nil
            }
            let text = String(cString: textCString)
            content = .text(text)
        } else { // file URL
            guard let urlCString = sqlite3_column_text(statement, 3) else {
                debugLogger.log("Failed to read URL content - null pointer", level: .error)
                debugLogger.logFunctionExit()
                return nil
            }
            let urlString = String(cString: urlCString)
            guard let url = URL(string: urlString) else { 
                debugLogger.log("Failed to parse clip URL", level: .error)
                debugLogger.logFunctionExit()
                return nil 
            }
            content = .fileURL(url)
        }
        
        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
        
        // Safely read optional string fields
        let bundleId: String? = {
            guard let cString = sqlite3_column_text(statement, 5) else { return nil }
            return String(cString: cString)
        }()
        
        let appName: String? = {
            guard let cString = sqlite3_column_text(statement, 6) else { return nil }
            return String(cString: cString)
        }()
        
        let isPinned = sqlite3_column_int(statement, 7) == 1
        
        let attachmentData: Data? = {
            let blob = sqlite3_column_blob(statement, 8)
            let size = sqlite3_column_bytes(statement, 8)
            return blob != nil ? Data(bytes: blob!, count: Int(size)) : nil
        }()
        
        let attachmentFilename: String? = {
            guard let cString = sqlite3_column_text(statement, 9) else { return nil }
            return String(cString: cString)
        }()
        
        let attachmentFileExtension: String? = {
            guard let cString = sqlite3_column_text(statement, 10) else { return nil }
            return String(cString: cString)
        }()
        
        let attachmentUTI: String? = {
            guard let cString = sqlite3_column_text(statement, 11) else { return nil }
            return String(cString: cString)
        }()
        
        let physicalFileName: String? = {
            guard let cString = sqlite3_column_text(statement, 12) else { return nil }
            return String(cString: cString)
        }()
        let formattedContent: Data? = {
            guard let blob = sqlite3_column_blob(statement, 13) else { return nil }
            return Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 13)))
        }()
        let windowTitle = sqlite3_column_text(statement, 14).map { String(cString: $0) }
        debugLogger.log("Creating ClipboardItem with all parsed data", level: .debug)
        debugLogger.log("UUID: \(uuid), bundleId: \(bundleId ?? "nil"), appName: \(appName ?? "nil")", level: .debug)
        
        let item = ClipboardItem(
            id: uuid,
            content: content,
            timestamp: timestamp,
            isPinned: isPinned,
            sourceAppBundleIdentifier: bundleId,
            sourceAppName: appName,
            sourceWindowTitle: windowTitle,
            attachmentData: attachmentData,
            isSymlinked: false,
            physicalFileName: physicalFileName,
            attachmentFilename: attachmentFilename,
            attachmentFileExtension: attachmentFileExtension,
            attachmentUTI: attachmentUTI,
            formattedContent: formattedContent
        )
        
        debugLogger.log("Successfully created ClipboardItem with ID: \(item.id)", level: .debug)
        debugLogger.logFunctionExit()
        
        return item
    }
    
    private func createClipboardItemFromDeletedRow(statement: OpaquePointer?) -> ClipboardItem? {
        debugLogger.logFunctionEntry()
        
        guard let statement = statement else { 
            debugLogger.logCrashPrevention("Statement is nil in createClipboardItemFromDeletedRow")
            return nil 
        }
        
        // Read ID
        let idString = String(cString: sqlite3_column_text(statement, 0))
        debugLogger.logDatabaseOperation("Reading row", details: "ID string: \(idString)")
        
        guard let uuid = UUID(uuidString: idString) else { 
            debugLogger.logError(NSError(domain: "DatabaseManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid UUID string: \(idString)"]), context: "createClipboardItemFromDeletedRow")
            return nil 
        }
        
        debugLogger.logDatabaseOperation("UUID parsed successfully", details: "UUID: \(uuid)")
        
        // Read content
        let contentType = sqlite3_column_int(statement, 1)
        debugLogger.logDatabaseOperation("Content type", details: "Type: \(contentType)")
        
        let content: ClipboardContent
        
        if contentType == 0 { // text
            let text = String(cString: sqlite3_column_text(statement, 2))
            content = .text(text)
            debugLogger.logDatabaseOperation("Created text content", details: "Length: \(text.count)")
        } else { // file URL
            let urlString = String(cString: sqlite3_column_text(statement, 3))
            guard let url = URL(string: urlString) else { 
                debugLogger.logError(NSError(domain: "DatabaseManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid clip URL"]), context: "createClipboardItemFromDeletedRow")
                return nil 
            }
            content = .fileURL(url)
        }
        
        // Read timestamp
        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
        debugLogger.logDatabaseOperation("Timestamp parsed", details: "Date: \(timestamp)")
        
        // Read optional fields
        let bundleId = sqlite3_column_text(statement, 5) != nil ? 
            String(cString: sqlite3_column_text(statement, 5)) : nil
        let appName = sqlite3_column_text(statement, 6) != nil ? 
            String(cString: sqlite3_column_text(statement, 6)) : nil
        
        debugLogger.logDatabaseOperation("App info", details: "Bundle: \(bundleId ?? "nil"), Name: \(appName ?? "nil")")
        
        let wasPinned = sqlite3_column_int(statement, 7) == 1
        
        let attachmentDeleted = sqlite3_column_int(statement, 13) == 1
        
        let attachmentData: Data? = {
            if attachmentDeleted { return nil }
            let blob = sqlite3_column_blob(statement, 8)
            let size = sqlite3_column_bytes(statement, 8)
            return blob != nil ? Data(bytes: blob!, count: Int(size)) : nil
        }()
        
        debugLogger.logDatabaseOperation("Attachment data", details: "Deleted: \(attachmentDeleted), Size: \(attachmentData?.count ?? 0)")
        
        let attachmentFilename = sqlite3_column_text(statement, 9) != nil ? 
            String(cString: sqlite3_column_text(statement, 9)) : nil
        let attachmentFileExtension = sqlite3_column_text(statement, 10) != nil ? 
            String(cString: sqlite3_column_text(statement, 10)) : nil
        let attachmentUTI = sqlite3_column_text(statement, 11) != nil ? 
            String(cString: sqlite3_column_text(statement, 11)) : nil
        let physicalFileName = attachmentDeleted ? nil : (sqlite3_column_text(statement, 12) != nil ? 
            String(cString: sqlite3_column_text(statement, 12)) : nil)
        let formattedContent: Data? = {
            guard let blob = sqlite3_column_blob(statement, 15) else { return nil }
            return Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 15)))
        }()
        let windowTitle = sqlite3_column_text(statement, 16).map { String(cString: $0) }
        
        debugLogger.logDatabaseOperation("Attachment metadata", details: "Filename: \(attachmentFilename ?? "nil"), Extension: \(attachmentFileExtension ?? "nil"), UTI: \(attachmentUTI ?? "nil"), Physical: \(physicalFileName ?? "nil")")
        
        let item = ClipboardItem(
            id: uuid,
            content: content,
            timestamp: timestamp,
            isPinned: wasPinned,
            sourceAppBundleIdentifier: bundleId,
            sourceAppName: appName,
            sourceWindowTitle: windowTitle,
            attachmentData: attachmentData,
            isSymlinked: false,
            physicalFileName: physicalFileName,
            attachmentFilename: attachmentFilename,
            attachmentFileExtension: attachmentFileExtension,
            attachmentUTI: attachmentUTI,
            formattedContent: formattedContent
        )
        
        debugLogger.logDatabaseOperation("ClipboardItem created successfully", details: "ID: \(item.id)")
        debugLogger.logFunctionExit()
        
        return item
    }
    
    func updatePinnedStatus(itemId: UUID, isPinned: Bool) {
        writeLock.lock()
        defer { writeLock.unlock() }
        // Keep this update compatible with older databases that may not have `updated_at`.
        let updateSQL = "UPDATE clipboard_history SET is_pinned = ? WHERE id = ?;"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, updateSQL, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int(statement, 1, isPinned ? 1 : 0)
            bindString(statement, itemId.uuidString, at: 2)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE {
                let changedRows = sqlite3_changes(db)
                if changedRows == 0 {
                    print("DatabaseManager: Pin update touched 0 rows for \(itemId). Item not found in clipboard_history?")
                }
            } else {
                let errorMessage = String(cString: sqlite3_errmsg(db))
                print("DatabaseManager: Failed to update pinned status for \(itemId): \(errorMessage)")
            }
        } else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            print("DatabaseManager: Failed to prepare pin update statement: \(errorMessage)")
        }
        sqlite3_finalize(statement)
    }
    
    func unpinAllItems() {
        writeLock.lock()
        defer { writeLock.unlock() }
        // Keep this update compatible with older databases that may not have `updated_at`.
        let updateSQL = "UPDATE clipboard_history SET is_pinned = 0;"
        executeSQL(updateSQL, errorMessage: "Failed to unpin all items")
    }
    
    func clearNonPinnedItems() throws {
        _ = try moveClipboardRows(toArchive: true, predicates: ["is_pinned = 0"])
    }

    func clearAllItems() throws {
        _ = try moveClipboardRows(toArchive: true, predicates: ["1"])
    }
}
