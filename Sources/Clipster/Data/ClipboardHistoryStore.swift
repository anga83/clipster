import Foundation
import Combine
import AppKit
import UniformTypeIdentifiers

/// Shared between an asynchronous search task and its SQLite progress callback.
final class SearchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Manages the collection of clipboard items using SQLite database.
/// This class is an `ObservableObject` to allow SwiftUI views to react to its changes.
@MainActor
class ClipboardHistoryStore: ObservableObject {
    struct FilterMetadata {
        let appNames: [String]
        let oldestDate: Date?
        let newestDate: Date?
    }

    @Published var items: [ClipboardItem] = []
    @Published var isInitialLoadComplete: Bool = false
    @Published var totalItemCount: Int = 0
    private let databaseManager: DatabaseManager?
    let isDemoMode: Bool
    private var cancellables = Set<AnyCancellable>()
    private let debugLogger = DebugLogger.shared
    private let backupExportService = BackupExportService()
    private let countRefreshBatchSize = 10
    private var newItemsSinceLastCountRefresh = 0
    private var isRefreshingTotalCount = false
    private var exportProgressWindowController: ExportProgressWindowController?

    private let settingsStore: SettingsStore

    init(settingsStore: SettingsStore, demoMode: Bool = false) {
        debugLogger.logFunctionEntry()
        debugLogger.log("Initializing ClipboardHistoryStore", level: .info)
        
        self.settingsStore = settingsStore
        self.isDemoMode = demoMode

        if demoMode {
            self.databaseManager = nil
            self.items = DemoClipFactory.makeClips()
            self.totalItemCount = self.items.count
            self.isInitialLoadComplete = true
            debugLogger.log("Loaded in-memory demo clips; database access is disabled", level: .info)
            debugLogger.logFunctionExit()
            return
        }

        self.databaseManager = DatabaseManager()
        debugLogger.log("DatabaseManager created", level: .info)
        
        loadItemsFromDatabase()
        debugLogger.log("Initial items loaded from database", level: .info)
        
        debugLogger.logFunctionExit()
    }

    // MARK: - Private Methods

    private func loadItemsFromDatabase() {
        guard let db = databaseManager else { return }
        debugLogger.logFunctionEntry()
        debugLogger.log("Loading items from database asynchronously (Sequoia compatibility)", level: .info)

        let limitParam = max(50, min(5000, settingsStore.recentUnpinnedInitialLoadLimit))
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            // Get total count for UI while keeping list slim
            let total = db.countAllClipboardItems()
            let pinned = db.loadPinnedItems()
            let recentUnpinned = db.loadRecentUnpinnedItems(limit: limitParam)
            // Merge: pinned first (newest first), then recent unpinned (they are already newest-first)
            // Avoid duplicates if any item is pinned and also in recent unpinned
            var seen = Set<UUID>()
            var merged: [ClipboardItem] = []
            for it in pinned where !seen.contains(it.id) { merged.append(it); seen.insert(it.id) }
            for it in recentUnpinned where !seen.contains(it.id) { merged.append(it); seen.insert(it.id) }

            let totalConst = total
            let mergedConst = merged
            let pinnedCount = pinned.count
            let recentCount = recentUnpinned.count
            await MainActor.run {
                self.totalItemCount = totalConst
                self.newItemsSinceLastCountRefresh = 0
                self.items = mergedConst
                self.debugLogger.log("Loaded pinned (\(pinnedCount)) + recent unpinned (\(recentCount))", level: .info)
                // Defer enabling the monitor slightly to avoid re-entrant NSTableView delegate warnings
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.isInitialLoadComplete = true
                }
            }
        }
    }

    /// Public refresh to apply changed limits without app restart
    func refreshInitialLoad() {
        guard !isDemoMode else { return }
        loadItemsFromDatabase()
    }

    private func refreshTotalItemCountIfNeeded(force: Bool = false) {
        guard let db = databaseManager else { return }
        guard force || newItemsSinceLastCountRefresh >= countRefreshBatchSize else {
            return
        }
        guard !isRefreshingTotalCount else {
            return
        }

        isRefreshingTotalCount = true
        newItemsSinceLastCountRefresh = 0

        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            let latestCount = db.countAllClipboardItems()
            await MainActor.run {
                self.totalItemCount = latestCount
                self.isRefreshingTotalCount = false
            }
        }
    }

    // MARK: - Searching all history without loading everything into memory
    func searchAllHistory(_ text: String, sourceAppName: String? = nil) -> [ClipboardItem] {
        if isDemoMode {
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return items.filter { item in
                (sourceAppName == nil || item.sourceAppName == sourceAppName)
                    && (query.isEmpty || itemMatchesSearch(item, query: query))
            }
        }
        // Run synchronously using lightweight DB path; callers can update UI on main.
        guard let db = databaseManager else { return [] }
        return db.searchClipboardItems(query: text, sourceAppName: sourceAppName, limit: 2000)
    }

    func loadFilterMetadata() -> FilterMetadata {
        if isDemoMode {
            return FilterMetadata(
                appNames: Array(Set(items.compactMap(\.sourceAppName))).sorted(),
                oldestDate: items.map(\.timestamp).min(),
                newestDate: items.map(\.timestamp).max()
            )
        }
        guard let databaseManager else { return FilterMetadata(appNames: [], oldestDate: nil, newestDate: nil) }
        let meta = databaseManager.loadFilterMetadata()
        return FilterMetadata(appNames: meta.appNames, oldestDate: meta.oldestDate, newestDate: meta.newestDate)
    }

    func loadFilterMetadataAsync() async -> FilterMetadata {
        guard !isDemoMode, let db = databaseManager else { return loadFilterMetadata() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let meta = db.loadFilterMetadata()
                let result = FilterMetadata(appNames: meta.appNames, oldestDate: meta.oldestDate, newestDate: meta.newestDate)
                continuation.resume(returning: result)
            }
        }
    }

    func queryHistoryForFilters(
        searchText: String,
        sourceAppNames: Set<String>,
        pinnedOnly: Bool,
        useDateRange: Bool,
        startDate: Date,
        endDate: Date,
        useTextLength: Bool,
        minTextLength: Int,
        maxTextLength: Int,
        useUnlimitedMaxTextLength: Bool
    ) -> [ClipboardItem] {
        if isDemoMode {
            return cachedItemsMatching(
                matching: searchText,
                sourceAppNames: sourceAppNames,
                pinnedOnly: pinnedOnly,
                useDateRange: useDateRange,
                startDate: startDate,
                endDate: endDate,
                useTextLength: useTextLength,
                minTextLength: minTextLength,
                maxTextLength: maxTextLength,
                useUnlimitedMaxTextLength: useUnlimitedMaxTextLength
            )
        }
        let normalizedSearchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerDate = min(startDate, endDate)
        let upperDate = max(startDate, endDate)
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: lowerDate)
        let endOfDay = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: calendar.startOfDay(for: upperDate)) ?? upperDate
        let normalizedMinTextLength = max(0, minTextLength)
        let normalizedMaxTextLength = max(normalizedMinTextLength, maxTextLength)

        guard let databaseManager else { return [] }
        return databaseManager.queryClipboardItems(
            searchText: normalizedSearchText,
            sourceAppNames: Array(sourceAppNames),
            pinnedOnly: pinnedOnly,
            startDate: useDateRange ? startOfDay : nil,
            endDate: useDateRange ? endOfDay : nil,
            minTextLength: useTextLength ? normalizedMinTextLength : nil,
            maxTextLength: useTextLength ? (useUnlimitedMaxTextLength ? nil : normalizedMaxTextLength) : nil
        )
    }

    func queryHistoryForFiltersAsync(
        searchText: String,
        sourceAppNames: Set<String>,
        pinnedOnly: Bool,
        useDateRange: Bool,
        startDate: Date,
        endDate: Date,
        useTextLength: Bool,
        minTextLength: Int,
        maxTextLength: Int,
        useUnlimitedMaxTextLength: Bool
    ) async -> [ClipboardItem] {
        if isDemoMode {
            return queryHistoryForFilters(
                searchText: searchText,
                sourceAppNames: sourceAppNames,
                pinnedOnly: pinnedOnly,
                useDateRange: useDateRange,
                startDate: startDate,
                endDate: endDate,
                useTextLength: useTextLength,
                minTextLength: minTextLength,
                maxTextLength: maxTextLength,
                useUnlimitedMaxTextLength: useUnlimitedMaxTextLength
            )
        }
        let normalizedSearchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerDate = min(startDate, endDate)
        let upperDate = max(startDate, endDate)
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: lowerDate)
        let endOfDay = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: calendar.startOfDay(for: upperDate)) ?? upperDate
        let normalizedMinTextLength = max(0, minTextLength)
        let normalizedMaxTextLength = max(normalizedMinTextLength, maxTextLength)
        let selectedApps = Array(sourceAppNames)
        guard let db = databaseManager else { return [] }

        let cancellation = SearchCancellation()
        return await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard !cancellation.isCancelled else { continuation.resume(returning: []); return }
                let items = db.queryClipboardItems(
                    searchText: normalizedSearchText,
                    sourceAppNames: selectedApps,
                    pinnedOnly: pinnedOnly,
                    startDate: useDateRange ? startOfDay : nil,
                    endDate: useDateRange ? endOfDay : nil,
                    minTextLength: useTextLength ? normalizedMinTextLength : nil,
                    maxTextLength: useTextLength ? (useUnlimitedMaxTextLength ? nil : normalizedMaxTextLength) : nil,
                    cancellation: cancellation
                )
                guard !cancellation.isCancelled else { continuation.resume(returning: []); return }
                continuation.resume(returning: items.sorted {
                    $0.timestamp == $1.timestamp ? $0.id.uuidString > $1.id.uuidString : $0.timestamp > $1.timestamp
                })
            }
          }
        } onCancel: { cancellation.cancel() }
    }

    func loadTimelineWindowAsync(around itemID: UUID) async -> [ClipboardItem] {
        if isDemoMode {
            let sortedItems = items.sorted { $0.timestamp > $1.timestamp }
            guard let index = sortedItems.firstIndex(where: { $0.id == itemID }) else { return [] }
            let lowerBound = max(0, index - 100)
            let upperBound = min(sortedItems.count, index + 101)
            return Array(sortedItems[lowerBound..<upperBound])
        }
        guard let db = databaseManager else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: db.loadTimelineWindow(around: itemID, radius: 100))
            }
        }
    }

    func loadTimelinePageAsync(olderThan cursor: ClipboardItem?, limit: Int = 100) async -> [ClipboardItem] {
        if isDemoMode { return demoTimelinePage(olderThan: cursor, limit: limit) }
        guard let db = databaseManager else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: db.loadTimelinePage(olderThan: cursor, limit: limit))
            }
        }
    }

    func loadTimelinePageAsync(newerThan cursor: ClipboardItem?, limit: Int = 100) async -> [ClipboardItem] {
        if isDemoMode { return demoTimelinePage(newerThan: cursor, limit: limit) }
        guard let db = databaseManager else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: db.loadTimelinePage(newerThan: cursor, limit: limit))
            }
        }
    }

    func cachedItemsMatching(
        matching searchText: String,
        sourceAppNames: Set<String>,
        pinnedOnly: Bool,
        useDateRange: Bool,
        startDate: Date,
        endDate: Date,
        useTextLength: Bool,
        minTextLength: Int,
        maxTextLength: Int,
        useUnlimitedMaxTextLength: Bool
    ) -> [ClipboardItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerDate = min(startDate, endDate)
        let upperDate = max(startDate, endDate)
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: lowerDate)
        let endOfDay = calendar.date(
            byAdding: DateComponents(day: 1, second: -1),
            to: calendar.startOfDay(for: upperDate)
        ) ?? upperDate
        let minimumLength = max(0, minTextLength)
        let maximumLength = max(minimumLength, maxTextLength)

        return items.filter { item in
            if !sourceAppNames.isEmpty, !sourceAppNames.contains(item.sourceAppName ?? "") { return false }
            if pinnedOnly && !item.isPinned { return false }
            if useDateRange && !(startOfDay...endOfDay).contains(item.timestamp) { return false }
            if !query.isEmpty && !itemMatchesSearch(item, query: query) { return false }

            if useTextLength {
                guard case .text(let text) = item.content,
                      text.count >= minimumLength,
                      useUnlimitedMaxTextLength || text.count <= maximumLength else {
                    return false
                }
            }
            return true
        }
    }

    private func itemMatchesSearch(_ item: ClipboardItem, query: String) -> Bool {
        let value: String
        switch item.content {
        case .text(let text): value = text
        case .fileURL(let url): value = url.absoluteString
        }
        // SQLite LIKE folds ASCII case but preserves case for non-ASCII characters.
        func folded(_ text: String) -> Data {
            Data(text.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 })
        }
        return folded(value).range(of: folded(query)) != nil
    }

    private func demoTimelinePage(olderThan cursor: ClipboardItem?, limit: Int) -> [ClipboardItem] {
        let sortedItems = items.sorted { $0.timestamp > $1.timestamp }
        guard let cursor, let index = sortedItems.firstIndex(where: { $0.id == cursor.id }) else { return [] }
        return Array(sortedItems.dropFirst(index + 1).prefix(max(1, limit)))
    }

    private func demoTimelinePage(newerThan cursor: ClipboardItem?, limit: Int) -> [ClipboardItem] {
        let sortedItems = items.sorted { $0.timestamp > $1.timestamp }
        guard let cursor, let index = sortedItems.firstIndex(where: { $0.id == cursor.id }) else { return [] }
        return Array(sortedItems.prefix(index).suffix(max(1, limit)))
    }

    // MARK: - Public Methods

    /// Adds a new item to the top of the history.
    func addItem(_ item: ClipboardItem) {
        guard !isDemoMode, let databaseManager else { return }
        debugLogger.logFunctionEntry()
        debugLogger.log("Attempting to add item with ID: \(item.id)", level: .info)
        debugLogger.log("Item content: \(item.content)", level: .info)
        
        // Avoid adding duplicates of the most recent item
        if let lastItem = items.first, 
           lastItem.content == item.content, 
           lastItem.attachmentData == item.attachmentData,
           lastItem.formattedContent == item.formattedContent {
            debugLogger.log("Skipping duplicate item", level: .info)
            debugLogger.logFunctionExit()
            return
        }
        
        debugLogger.log("Item is not a duplicate, proceeding with database insert", level: .info)
        
        // Insert to database first
        debugLogger.log("Calling databaseManager.insertClipboardItem", level: .info)
        databaseManager.insertClipboardItem(item)
        totalItemCount += 1
        newItemsSinceLastCountRefresh += 1
        refreshTotalItemCountIfNeeded()
        
        // Update local array on next runloop tick to avoid reentrancy in NSTableView delegate callbacks
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.items.insert(item, at: 0)
            self.debugLogger.log("Successfully added item to local array. New count: \(self.items.count)", level: .info)
        }
        
        debugLogger.logFunctionExit()
    }

    /// Removes an item and moves it to archive
    func removeItem(withId id: UUID) {
        guard !isDemoMode, let databaseManager else { return }
        debugLogger.logFunctionEntry()
        debugLogger.log("Attempting to remove item with ID: \(id)", level: .info)
        
        guard let index = items.firstIndex(where: { $0.id == id }) else { 
            debugLogger.log("ERROR: Item with ID \(id) not found in items array", level: .error)
            debugLogger.logFunctionExit()
            return 
        }
        
        let item = items[index]
        debugLogger.log("Found item to remove: content=\(item.content)", level: .info)
        
        // Move to archive (recently_deleted table)
        debugLogger.log("Calling databaseManager.deleteClipboardItem", level: .info)
        databaseManager.deleteClipboardItem(item)
        
        // Remove from local array - this makes it disappear from the UI
        items.remove(at: index)
        totalItemCount = max(0, totalItemCount - 1)
        debugLogger.log("Successfully removed item from local array. New count: \(items.count)", level: .info)
        
        print("ClipboardHistoryStore: Moved item \(id) to archive")
        debugLogger.logFunctionExit()
    }

    /// Removes an item and moves it to archive (does NOT delete physical files)
    func removeItemAndCleanup(_ item: ClipboardItem, settingsStore: SettingsStore) {
        guard !isDemoMode else { return }
        // Only move to archive, don't delete physical files yet
        // Physical files should only be deleted when:
        // 1. Item is permanently deleted from archive manually
        // 2. Item expires based on retention period
        removeItem(withId: item.id)
        
        // Note: Physical files are preserved for potential restore
        print("ClipboardHistoryStore: Moved item \(item.id) to archive (physical files preserved)")
    }

    /// Toggles pin status for an item
    func togglePin(for item: ClipboardItem) {
        guard !isDemoMode, let databaseManager else { return }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index].isPinned.toggle()
            databaseManager.updatePinnedStatus(itemId: item.id, isPinned: items[index].isPinned)
        } else {
            // Item can come from full-history search/filter query and may not be in the initial in-memory subset.
            databaseManager.updatePinnedStatus(itemId: item.id, isPinned: !item.isPinned)
            // Refresh merged initial view so newly pinned/unpinned items are reflected after this action.
            loadItemsFromDatabase()
        }
        print("ClipboardHistoryStore: Toggled pin for item \(item.id)")
    }

    /// Pins an item
    func pinItem(withId id: UUID) {
        guard !isDemoMode, let databaseManager else { return }
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].isPinned = true
        }
        databaseManager.updatePinnedStatus(itemId: id, isPinned: true)
        if !items.contains(where: { $0.id == id }) {
            loadItemsFromDatabase()
        }
    }

    /// Unpins an item
    func unpinItem(withId id: UUID) {
        guard !isDemoMode, let databaseManager else { return }
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].isPinned = false
        }
        databaseManager.updatePinnedStatus(itemId: id, isPinned: false)
        if !items.contains(where: { $0.id == id }) {
            loadItemsFromDatabase()
        }
    }

    /// Clears all non-pinned items
    func clearNonPinnedItems() {
        guard !isDemoMode, let databaseManager else { return }
        databaseManager.clearNonPinnedItems()
        items.removeAll { !$0.isPinned }
        refreshTotalItemCountIfNeeded(force: true)
        print("ClipboardHistoryStore: Cleared non-pinned items")
    }

    /// Clears all items including pinned ones
    func clearAllItems() {
        guard !isDemoMode, let databaseManager else { return }
        databaseManager.clearAllItems()
        items.removeAll()
        totalItemCount = 0
        newItemsSinceLastCountRefresh = 0
        print("ClipboardHistoryStore: Cleared all items")
    }

    /// Unpins all items
    func unpinAllItems() {
        guard !isDemoMode, let databaseManager else { return }
        for index in items.indices {
            items[index].isPinned = false
        }
        databaseManager.unpinAllItems()
        print("ClipboardHistoryStore: Unpinned all items")
    }

    // MARK: - Archive Management

    /// Gets all archived (recently deleted) clipboard items
    func getArchivedItems() -> [ClipboardItem] {
        guard let databaseManager else { return [] }
        debugLogger.logFunctionEntry()
        debugLogger.logArchiveOperation("Starting getArchivedItems", details: "Calling databaseManager.loadRecentlyDeletedItems()")
        
        let items = databaseManager.loadRecentlyDeletedItems()
        debugLogger.logArchiveOperation("Successfully loaded archived items", details: "Count: \(items.count)")
        
        for (index, item) in items.enumerated() {
            debugLogger.log("Item \(index): ID=\(item.id), content=\(item.content)", level: .debug)
        }
        
        debugLogger.logFunctionExit()
        return items
    }

    /// Restores an item from the archive back to active history
    func restoreFromArchive(_ itemId: UUID) {
        guard !isDemoMode, let databaseManager else { return }
        databaseManager.restoreFromRecentlyDeleted(itemId)
        loadItemsFromDatabase() // Refresh the view
        print("ClipboardHistoryStore: Restored item \(itemId) from archive")
    }

    /// Permanently deletes an item from the archive
    func permanentlyDeleteFromArchive(_ itemId: UUID, settingsStore: SettingsStore) {
        guard !isDemoMode, let databaseManager else { return }
        guard !itemId.uuidString.isEmpty else {
            print("ClipboardHistoryStore ERROR: Invalid UUID for permanent delete")
            return
        }
        
        // Get the item before deleting to clean up attachments
        if let item = databaseManager.getRecentlyDeletedItem(itemId) {
            // Clean up physical files if needed
            if let physicalFileName = item.physicalFileName {
                settingsStore.deletePhysicalFile(filename: physicalFileName)
            }
        }
        
        databaseManager.permanentlyDeleteFromArchive(itemId, settingsStore: settingsStore)
        print("ClipboardHistoryStore: Permanently deleted item \(itemId)")
    }

    /// Cleans up old archived items based on retention settings
    func cleanupOldArchivedItems(textRetentionDays: Int, attachmentRetentionDays: Int, settingsStore: SettingsStore) {
        guard !isDemoMode, let databaseManager else { return }
        // Skip cleanup for "Never" values (-1)
        if textRetentionDays == -1 && attachmentRetentionDays == -1 {
            print("ClipboardHistoryStore: Both retention periods set to 'Never', skipping cleanup")
            return
        }
        
        // Get physical file names that will be deleted by the cleanup
        let physicalFilenames = databaseManager.getPhysicalFilenamesForCleanup(
            textRetentionDays: textRetentionDays, 
            attachmentRetentionDays: attachmentRetentionDays
        )
        
        // Delete physical files before database cleanup
        for filename in physicalFilenames {
            let fileURL = settingsStore.getAttachmentsDirectoryURL().appendingPathComponent(filename)
            do {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                    print("ClipboardHistoryStore: Deleted physical file for expired archive item: \(filename)")
                }
            } catch {
                print("ClipboardHistoryStore: Failed to delete physical file \(filename): \(error)")
            }
        }
        
        // Now perform the database cleanup
        databaseManager.cleanupOldArchivedItems(textRetentionDays: textRetentionDays, attachmentRetentionDays: attachmentRetentionDays)
        
        let textMsg = textRetentionDays == -1 ? "Never" : "\(textRetentionDays) days"
        let attachmentMsg = attachmentRetentionDays == -1 ? "Never" : "\(attachmentRetentionDays) days"
        print("ClipboardHistoryStore: Cleaned up archived items (Text: \(textMsg), Attachments: \(attachmentMsg))")
    }
    
    // Legacy method for backward compatibility
    func cleanupOldArchivedItems(retentionDays: Int, settingsStore: SettingsStore) {
        cleanupOldArchivedItems(textRetentionDays: retentionDays, attachmentRetentionDays: retentionDays, settingsStore: settingsStore)
    }
    
    // MARK: - Import/Export Methods
    
    /// Exports a full backup as ZIP (SQLite DB + settings + attachments).
    func exportHistory(settingsStore: SettingsStore) {
        guard !isDemoMode else { return }
        let progressWindow = ExportProgressWindowController()
        exportProgressWindowController = progressWindow
        progressWindow.update(status: "Preparing backup ...", progress: 0.01)
        progressWindow.show()

        let supportDirectoryURL = settingsStore.getSupportDirectoryURL()
        let settingsFileURL = settingsStore.getSettingsFileURL()
        let attachmentsDirectoryURL = settingsStore.getAttachmentsDirectoryURL()
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "N/A"
        let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "N/A"
        let backupService = backupExportService

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            do {
                let preparedBackup = try backupService.prepareBackup(
                    supportDirectoryURL: supportDirectoryURL,
                    settingsFileURL: settingsFileURL,
                    attachmentsDirectoryURL: attachmentsDirectoryURL,
                    appVersion: appVersion,
                    appBuild: appBuild
                ) { status, progress in
                    DispatchQueue.main.async {
                        self.exportProgressWindowController?.update(status: status, progress: progress)
                    }
                }

                DispatchQueue.main.async {
                    self.finishExportPreparation(preparedBackup)
                }
            } catch {
                DispatchQueue.main.async {
                    self.handleExportFailure(error)
                }
            }
        }
    }
    
    /// Restores a full Clipster ZIP backup or merges it into the current history.
    func importHistory(settingsStore: SettingsStore) {
        guard !isDemoMode else { return }
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.zip]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Import Clipster Backup"
        openPanel.message = "Choose a ZIP backup created by Clipster's Export function."

        guard openPanel.runModal() == .OK, let archiveURL = openPanel.url else { return }

        let progressWindow = ExportProgressWindowController(title: "Clipster Backup Import")
        progressWindow.showIndeterminate(status: "Validating backup…")
        progressWindow.show()
        exportProgressWindowController = progressWindow

        let backupService = backupExportService
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let preparedImport = try backupService.prepareImport(from: archiveURL)
                DispatchQueue.main.async {
                    guard let self else {
                        try? FileManager.default.removeItem(at: preparedImport.temporaryDirectoryURL)
                        return
                    }
                    self.chooseImportMode(for: preparedImport)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finishImportWithError(error)
                }
            }
        }
    }

    private func chooseImportMode(for preparedImport: BackupExportService.PreparedImport) {
        guard !isDemoMode, let databaseManager else { return }
        exportProgressWindowController?.close()
        exportProgressWindowController = nil
        let settingsStore = self.settingsStore

        let mode: BackupExportService.ImportMode
        if hasExistingUserData(settingsStore: settingsStore) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Existing Clipster Data Found"
            alert.informativeText = "Choose whether to replace the current database, settings and attachments, or keep them and add clips from this backup. When merging, existing clips with the same ID and your current settings are kept."
            alert.addButton(withTitle: "Keep Existing & Merge")
            alert.addButton(withTitle: "Replace Existing Data")
            alert.addButton(withTitle: "Cancel")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                mode = .merge
            case .alertSecondButtonReturn:
                mode = .replace
            default:
                try? FileManager.default.removeItem(at: preparedImport.temporaryDirectoryURL)
                return
            }
        } else {
            mode = .replace
        }

        NotificationCenter.default.post(name: .clipsterPauseClipboardMonitoring, object: nil)
        let progressWindow = ExportProgressWindowController(title: "Clipster Backup Import")
        progressWindow.showIndeterminate(status: mode == .replace ? "Restoring backup…" : "Merging backup…")
        progressWindow.show()
        exportProgressWindowController = progressWindow

        let backupService = backupExportService
        let supportDirectoryURL = settingsStore.getSupportDirectoryURL()
        let settingsFileURL = settingsStore.getSettingsFileURL()
        let attachmentsDirectoryURL = supportDirectoryURL.appendingPathComponent("attachments", isDirectory: true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try backupService.applyImport(
                    preparedImport,
                    mode: mode,
                    supportDirectoryURL: supportDirectoryURL,
                    settingsFileURL: settingsFileURL,
                    attachmentsDirectoryURL: attachmentsDirectoryURL,
                    databaseManager: databaseManager
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        try? FileManager.default.removeItem(at: preparedImport.temporaryDirectoryURL)
                        NotificationCenter.default.post(name: .clipsterResumeClipboardMonitoring, object: nil)
                        return
                    }
                    if mode == .replace {
                        self.settingsStore.reloadFromPlist(resetToDefaultsIfMissing: true)
                    }
                    self.loadItemsFromDatabase()
                    self.finishImportSuccessfully(mode: mode, preparedImport: preparedImport)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finishImportWithError(error, preparedImport: preparedImport)
                    NotificationCenter.default.post(name: .clipsterResumeClipboardMonitoring, object: nil)
                }
            }
        }
    }

    private func hasExistingUserData(settingsStore: SettingsStore) -> Bool {
        guard let databaseManager else { return false }
        if databaseManager.hasStoredItems() { return true }
        if FileManager.default.fileExists(atPath: settingsStore.getSettingsFileURL().path) { return true }
        let attachmentsURL = settingsStore.getSupportDirectoryURL().appendingPathComponent("attachments", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: attachmentsURL.path).isEmpty) == false
    }

    private func finishImportSuccessfully(mode: BackupExportService.ImportMode, preparedImport: BackupExportService.PreparedImport) {
        exportProgressWindowController?.close()
        exportProgressWindowController = nil
        try? FileManager.default.removeItem(at: preparedImport.temporaryDirectoryURL)
        NotificationCenter.default.post(name: .clipsterResumeClipboardMonitoring, object: nil)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = mode == .replace ? "Backup Restored" : "Backup Merged"
        alert.informativeText = mode == .replace
            ? "The Clipster database, settings and attachments have been restored."
            : "Clips and archived items from the backup have been added. Your current settings were kept."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func finishImportWithError(_ error: Error, preparedImport: BackupExportService.PreparedImport? = nil) {
        exportProgressWindowController?.close()
        exportProgressWindowController = nil
        if let preparedImport {
            try? FileManager.default.removeItem(at: preparedImport.temporaryDirectoryURL)
        }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Import Failed"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func finishExportPreparation(_ preparedBackup: BackupExportService.PreparedBackup) {
        exportProgressWindowController?.update(status: "Backup preparation finished.", progress: 1.0)
        exportProgressWindowController?.close()
        exportProgressWindowController = nil

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.zip]
        savePanel.canCreateDirectories = true
        savePanel.title = "Save Backup"
        savePanel.message = "Choose where to save your Clipster backup ZIP."
        savePanel.nameFieldStringValue = preparedBackup.suggestedFileName

        guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else {
            try? FileManager.default.removeItem(at: preparedBackup.temporaryDirectoryURL)
            return
        }

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.copyItem(at: preparedBackup.archiveURL, to: destinationURL)
        } catch {
            showExportErrorAlert(message: error.localizedDescription)
        }

        try? FileManager.default.removeItem(at: preparedBackup.temporaryDirectoryURL)
    }

    private func handleExportFailure(_ error: Error) {
        exportProgressWindowController?.close()
        exportProgressWindowController = nil
        showExportErrorAlert(message: error.localizedDescription)
    }

    private func showExportErrorAlert(message: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Backup Export Failed"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    
    // MARK: - Sample Data for Previews
    
    /// Creates sample data for SwiftUI previews
    static func createSampleData() -> [ClipboardItem] {
        return [
            ClipboardItem(
                id: UUID(),
                content: .text("Sample clipboard text 1"),
                timestamp: Date(),
                isPinned: false,
                sourceAppBundleIdentifier: "com.apple.finder",
                sourceAppName: "Finder"
            ),
            ClipboardItem(
                id: UUID(),
                content: .text("Sample clipboard text 2"),
                timestamp: Date().addingTimeInterval(-3600),
                isPinned: true,
                sourceAppBundleIdentifier: "com.apple.safari",
                sourceAppName: "Safari"
            )
        ]
    }
}
