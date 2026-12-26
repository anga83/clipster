import SwiftUI
import UniformTypeIdentifiers

/// The main view for the Clipster application window.
struct ContentView: View {
    // Access the shared history store from the environment.
    @EnvironmentObject var historyStore: ClipboardHistoryStore
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject private var timelineNavigation: TimelineNavigationCoordinator
    @Environment(\.openWindow) private var openWindow

    /// Determines if the view is in a popover, which affects UI elements like the settings menu.
    let isPopover: Bool
    var isShortcutWindow = false
    @FocusState private var searchFocused: Bool
    @State private var searchTokens: [SearchFilterToken] = []
    @State private var selectedSearchTokenID: UUID?
    @State private var selectedSuggestionIndex: Int?

    @State private var isShowingClearOptions: Bool = false
    @State private var searchText: String = ""
    @State private var selectedSourceApps: Set<String> = []
    @State private var pinnedOnlyFilter: Bool = false
    @State private var useDateRangeFilter: Bool = false
    @State private var startDateFilter: Date = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var endDateFilter: Date = Date()
    @State private var useTextLengthFilter: Bool = false
    @State private var minTextLengthFilter: Int = 0
    @State private var maxTextLengthFilter: Int = 1000
    @State private var useUnlimitedMaxTextLengthFilter: Bool = false
    @State private var isShowingAdvancedFilters: Bool = false
    @State private var draftSelectedSourceApps: Set<String> = []
    @State private var draftAppSearchText: String = ""
    @State private var draftPinnedOnlyFilter: Bool = false
    @State private var draftUseDateRangeFilter: Bool = false
    @State private var draftStartDateFilter: Date = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var draftEndDateFilter: Date = Date()
    @State private var draftUseTextLengthFilter: Bool = false
    @State private var draftMinTextLengthFilter: Int = 0
    @State private var draftMaxTextLengthFilter: Int = 1000
    @State private var draftUseUnlimitedMaxTextLengthFilter: Bool = false
    @State private var filterAppMetadata: [String] = []
    @State private var filterOldestDate: Date?
    @State private var filterNewestDate: Date?
    @State private var isLoadingFilterMetadata = false
    @State private var queriedItems: [ClipboardItem] = []
    @State private var isRunningQuery = false
    @State private var queryRequestID: Int = 0
    @State private var metadataRequestID: Int = 0
    @State private var queryTask: Task<Void, Never>?
    @State private var metadataTask: Task<Void, Never>?
    @State private var timelineItems: [ClipboardItem]?
    @State private var timelineTask: Task<Void, Never>?
    @State private var isLoadingTimelineWindow = false
    @State private var isLoadingNewerTimelinePage = false
    @State private var isLoadingOlderTimelinePage = false
    @State private var timelineRequestID = 0
    @State private var hasNewerTimelineItems = true
    @State private var hasOlderTimelineItems = true
    @State private var timelineScrollTarget: UUID?
    @State private var timelineListIdentity = UUID()
    @State private var suspendAutomaticQuery = false
    @State private var isSelectionMode: Bool = false
    @State private var selectedItems: Set<UUID> = []
    @State private var lastSelectedItem: UUID? = nil
    @State private var isOptionKeyDown = false
    @State private var optionShortcutMonitor: Any?

    private var optionShortcutItems: [ClipboardItem] {
        (normalizedSearchText.isEmpty ? groupedItems.flatMap(\.items) : filteredItems).prefix(isShortcutWindow ? 8 : 7).map { $0 }
    }

    private static let filteredExportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }()

    private static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 0
        return formatter
    }()

    // Limit the number of items shown in the Menu Bar popover for responsiveness
    private let popoverMaxItems = 100

    // Base items used for filtering/grouping depending on context
    private var baseItems: [ClipboardItem] {
        if isPopover {
            // Use the most recent items only (items are already loaded newest-first from DB)
            return Array(historyStore.items.prefix(popoverMaxItems))
        }
        return historyStore.items
    }

    private var hasActiveFilters: Bool {
        !selectedSourceApps.isEmpty || pinnedOnlyFilter || useDateRangeFilter || useTextLengthFilter || !searchTokens.isEmpty
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shouldUseDatabaseQuery: Bool {
        !normalizedSearchText.isEmpty || hasActiveFilters
    }

    private var filteredItems: [ClipboardItem] {
        if let timelineItems { return timelineItems }
        if shouldUseDatabaseQuery { return queriedItems }
        return baseItems.sorted(by: Self.timelineOrder)
    }

    private static func timelineOrder(_ first: ClipboardItem, _ second: ClipboardItem) -> Bool {
        if first.timestamp != second.timestamp { return first.timestamp > second.timestamp }
        return first.id.uuidString > second.id.uuidString
    }

    private var sourceApps: [String] {
        let allApps = baseItems.compactMap { $0.sourceAppName }
        return Array(Set(allApps)).sorted()
    }

    private var searchSuggestions: [SearchQuery.Suggestion] {
        SearchQuery.suggestions(in: searchText, appNames: historyStore.items.compactMap(\.sourceAppName))?.1 ?? []
    }

    private func acceptSuggestion(_ suggestion: SearchQuery.Suggestion) {
        guard let (range, _) = SearchQuery.suggestions(in: searchText, appNames: historyStore.items.compactMap(\.sourceAppName)) else { return }
        searchText.replaceSubrange(range, with: suggestion.expression + " ")
        selectedSuggestionIndex = nil
    }

    private var groupedItems: [(title: String, items: [ClipboardItem])] {
        let calendar = Calendar.current
        let now = Date()
        let monthFormatter = DateFormatter()
        monthFormatter.dateFormat = "MMMM yyyy"

    let groups = Dictionary(grouping: filteredItems) { item -> String in
            if calendar.isDateInToday(item.timestamp) {
                return "Today"
            }
            if calendar.isDate(item.timestamp, equalTo: now, toGranularity: .weekOfYear) {
                return "This Week"
            }
            if calendar.isDate(item.timestamp, equalTo: now, toGranularity: .month) {
                return "This Month"
            }
            return monthFormatter.string(from: item.timestamp)
        }

        let sectionOrder = ["Today", "This Week", "This Month"]
        let sortedMonthKeys = groups.keys
            .filter { !sectionOrder.contains($0) }
            .sorted {
                guard let d1 = monthFormatter.date(from: $0), let d2 = monthFormatter.date(from: $1) else {
                    return false
                }
                return d1 > d2
            }

        let finalOrder = sectionOrder + sortedMonthKeys

        return finalOrder.compactMap { key in
            guard let items = groups[key] else { return nil }
            let sortedItems = items.sorted(by: Self.timelineOrder)
            return (title: key, items: sortedItems)
        }
    }

    private var windowContent: some View {
        VStack(spacing: 0) {
            searchBarView
            mainListView
            footerView
        }
        .frame(minWidth: 480, minHeight: isPopover ? 500 : 400)
        .background {
            if isShortcutWindow { QuickAccessBackground() }
        }
        .onAppear {
            installOptionShortcutMonitor()
            if isPopover { DispatchQueue.main.async { searchFocused = true } }
        }
        .onDisappear { removeOptionShortcutMonitor() }
        .modifier(HistorySearchModifier(searchText: $searchText, tokens: $searchTokens, enabled: !isShortcutWindow, suggestions: isPopover ? [] : searchSuggestions, accept: acceptSuggestion))
        .sheet(isPresented: $isShowingClearOptions) {
            ClearHistoryOptionsView(historyStore: historyStore, settingsStore: settingsStore)
                .presentationDetents([.height(520), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingAdvancedFilters) {
            advancedFiltersView
        }
        .toolbar {
            if !isPopover && !historyStore.isDemoMode {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { historyStore.importHistory(settingsStore: settingsStore) }) {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                    .help("Import history from a backup file")
                }
                
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { historyStore.exportHistory(settingsStore: settingsStore) }) {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .help("Export a full backup (database, settings, attachments)")
                }

                ToolbarItem(placement: .primaryAction) {
                    Button(action: { exportFilteredItemsAsJSON() }) {
                        Label("Export Filtered JSON", systemImage: "square.and.arrow.up.on.square")
                    }
                    .disabled(!shouldUseDatabaseQuery || filteredItems.isEmpty || isRunningQuery)
                    .help("Export currently filtered entries as JSON")
                }

                ToolbarItem(placement: .primaryAction) {
                    Button(action: { isShowingClearOptions = true }) {
                        Label("Clear History", systemImage: "trash")
                    }
                    .help("Clear clipboard history with options")
                }
                
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { toggleSelectionMode() }) {
                        if isSelectionMode {
                            Label("Cancel Selection", systemImage: "xmark.circle.fill")
                        } else {
                            Label("Select Items", systemImage: "checkmark.circle")
                        }
                    }
                    .foregroundColor(isSelectionMode ? .red : .accentColor)
                    .help(isSelectionMode ? "Exit selection mode" : "Select multiple items")
                }
            }
            
            // Selection Mode Toolbar
            if isSelectionMode && !isPopover && !historyStore.isDemoMode {
                ToolbarItem(placement: .status) {
                    HStack {
                        Button(selectedItems.count == filteredItems.count ? "Deselect All" : "Select All") {
                            if selectedItems.count == filteredItems.count {
                                selectedItems.removeAll()
                            } else {
                                selectedItems = Set(filteredItems.map { $0.id })
                            }
                        }
                        .disabled(filteredItems.isEmpty)
                        
                        Spacer()
                        
                        Text("\(selectedItems.count) of \(filteredItems.count) selected")
                            .foregroundColor(.secondary)
                            .font(.caption)
                        
                        Spacer()
                        
                        Button("Delete Selected", role: .destructive) {
                            deleteSelectedItems()
                        }
                        .disabled(selectedItems.isEmpty)
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal)
                }
            }

            ToolbarItem(placement: .primaryAction) {
                if isPopover {
                    Menu {
                        Button("Reset Filters") {
                            resetFilters()
                        }

                        Divider()
                        Text("Pinned Filter")

                        Button {
                            pinnedOnlyFilter.toggle()
                        } label: {
                            Label {
                                Text("Pinned Only")
                            } icon: {
                                if pinnedOnlyFilter {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        Divider()
                        Text("App Filter")

                        if !sourceApps.isEmpty {
                            ForEach(sourceApps, id: \.self) { appName in
                                Button {
                                    toggleSourceAppFilter(appName)
                                } label: {
                                    Label {
                                        Text(appName)
                                    } icon: {
                                        if selectedSourceApps.contains(appName) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
                            .symbolVariant(hasActiveFilters ? .fill : .none)
                    }
                    .help(hasActiveFilters ? "Filters active" : "Filter items")
                } else {
                    Button {
                        openAdvancedFiltersSheet()
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
                            .symbolVariant(hasActiveFilters ? .fill : .none)
                    }
                    .help(hasActiveFilters ? "Edit active filters" : "Open filters")
                }
            }
        }
    }

    private var searchObservedContent: some View {
        windowContent
        .onAppear {
            if !isPopover {
                timelineItems = nil
                timelineScrollTarget = nil
                isLoadingTimelineWindow = false
            }
            if !isPopover, let request = timelineNavigation.request {
                handleTimelineNavigation(request)
            } else {
                runQueryIfNeeded()
            }
        }
        .onChange(of: timelineNavigation.request) { _, request in
            guard !isPopover, let request else { return }
            handleTimelineNavigation(request)
        }
        .onChange(of: searchText) { _, value in
            selectedSearchTokenID = nil
            selectedSuggestionIndex = nil
            if let (token, range) = SearchQuery.completedFilter(in: value) {
                searchTokens.removeAll { $0.kind == token.kind }
                searchTokens.append(token)
                if token.kind == "app" && filterAppMetadata.isEmpty && !isLoadingFilterMetadata {
                    loadFilterMetadataForSheet()
                }
                searchText.replaceSubrange(range, with: " ")
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchText = ""
                }
                return
            }
            handleAutomaticQueryUpdate()
        }
        .onChange(of: searchTokens) { _, _ in
            selectedSearchTokenID = nil
            handleAutomaticQueryUpdate()
        }
        .onChange(of: searchFocused) { _, focused in
            if !focused { selectedSearchTokenID = nil }
        }
    }

    var body: some View {
        searchObservedContent
        .onChange(of: filterAppMetadata) { _, _ in
            if searchTokens.contains(where: { $0.kind == "app" }) { handleAutomaticQueryUpdate() }
        }
        .onChange(of: selectedSourceApps) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: pinnedOnlyFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: useDateRangeFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: startDateFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: endDateFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: useTextLengthFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: minTextLengthFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: maxTextLengthFilter) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onChange(of: historyStore.totalItemCount) { _, _ in
            handleAutomaticQueryUpdate()
        }
        .onReceive(historyStore.$items) { _ in
            handleAutomaticQueryUpdate()
        }
        .onDisappear {
            queryTask?.cancel()
            metadataTask?.cancel()
            timelineTask?.cancel()
            timelineRequestID += 1
            if !isPopover {
                timelineItems = nil
                timelineScrollTarget = nil
                isLoadingTimelineWindow = false
                timelineListIdentity = UUID()
                suspendAutomaticQuery = true
                searchText = ""
                searchTokens.removeAll()
                selectedSourceApps.removeAll()
                pinnedOnlyFilter = false
                useDateRangeFilter = false
                useTextLengthFilter = false
                suspendAutomaticQuery = false
            }
        }
    }
    
    @ViewBuilder
    private var searchBarView: some View {
        if isPopover {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                HStack(spacing: 4) {
                    ForEach(searchTokens) { token in
                        HStack(spacing: 3) {
                            Text(token.expression).lineLimit(1)
                            Button { searchTokens.removeAll { $0.id == token.id } } label: {
                                Image(systemName: "xmark.circle.fill")
                            }.buttonStyle(.plain)
                        }
                        .font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(selectedSearchTokenID == token.id ? 0.4 : 0.15), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(selectedSearchTokenID == token.id ? Color.accentColor : .clear, lineWidth: 1))
                    }
                    TextField("Search History", text: $searchText)
                        .focused($searchFocused)
                        .textFieldStyle(.plain)
                }
                .padding(4)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                if !searchText.isEmpty || !searchTokens.isEmpty {
                    Button(action: { searchText = ""; searchTokens.removeAll() }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.bar.opacity(0.3))
            .overlay(alignment: .bottomLeading) {
                if searchFocused && !searchSuggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(searchSuggestions.enumerated()), id: \.element) { index, suggestion in
                            Button { acceptSuggestion(suggestion) } label: {
                                Text(suggestion.label)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(selectedSuggestionIndex == index ? Color.accentColor.opacity(0.2) : .clear)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(width: 240)
                    .padding(4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .shadow(radius: 5, y: 2)
                    .padding(.leading, 32)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(y: 8)
                    .alignmentGuide(.bottom) { $0[.top] }
                }
            }
            .zIndex(1)
        }
    }

    @ViewBuilder
    private var mainListView: some View {
        ScrollViewReader { proxy in
            let shortcutIDs = optionShortcutItems.map(\.id)
            Group {
                if isPopover {
                    // Use ScrollView + LazyVStack in menu bar to avoid NSTableView reentrancy and heavy list overhead
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                            if normalizedSearchText.isEmpty {
                                ForEach(groupedItems, id: \.title) { group in
                                    Text(group.title)
                                        .font(.headline)
                                        .padding(.vertical, 4)
                                        .padding(.horizontal, 10)
                                    ForEach(group.items) { item in
                                        itemRowView(for: item, shortcutIndex: shortcutIDs.firstIndex(of: item.id)).padding(.horizontal, 6)
                                    }
                                }
                            } else {
                                Text("Results (\(filteredItems.count))")
                                    .font(.headline)
                                    .padding(.vertical, 4)
                                    .padding(.horizontal, 10)
                                ForEach(filteredItems) { item in
                                    itemRowView(for: item, shortcutIndex: shortcutIDs.firstIndex(of: item.id)).padding(.horizontal, 6)
                                }
                            }
                        }
                    }
                } else {
                    List {
                        if normalizedSearchText.isEmpty {
                            ForEach(groupedItems, id: \.title) { group in
                                Section(header: Text(group.title).font(.headline).padding(.vertical, 4)) {
                                    ForEach(group.items) { item in itemRowView(for: item) }
                                }
                            }
                        } else {
                            Section(header: Text("Results (\(filteredItems.count))").font(.headline).padding(.vertical, 4)) {
                                ForEach(filteredItems) { item in itemRowView(for: item) }
                            }
                        }
                    }
                    .id(timelineListIdentity)
                    .listStyle(.sidebar)
                    // Disable implicit animations to avoid NSTableView reentrant delegate warnings on macOS Sequoia
                    .transaction { txn in txn.animation = nil }
                }
            }
            .overlay { emptyStateView }
            .onChange(of: timelineScrollTarget) { _, itemID in
                guard let itemID else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(itemID, anchor: .center)
                    timelineScrollTarget = nil
                }
            }
            .onAppear {
                guard !isPopover else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    guard timelineItems == nil, timelineScrollTarget == nil else { return }
                    if let firstItem = filteredItems.first { proxy.scrollTo(firstItem.id, anchor: .top) }
                }
            }
        }
    }
    
    @ViewBuilder
    private func itemRowView(for item: ClipboardItem, shortcutIndex: Int? = nil) -> some View {
        // Quiet debug: removed noisy per-row print that flooded the console
        ClipboardItemRowView(
            item: item,
            isReadOnly: historyStore.isDemoMode,
            deleteAction: {
                // Perform deletion without implicit list animations to avoid reentrancy
                historyStore.removeItemAndCleanup(item, settingsStore: settingsStore)
            },
            showInTimelineAction: normalizedSearchText.isEmpty ? nil : {
                timelineNavigation.show(itemID: item.id)
                if isPopover { openMainWindowFromPopoverMenu() }
            },
            isSelectionMode: isSelectionMode,
            isSelected: selectedItems.contains(item.id),
            onSelectionToggle: {
                handleItemSelection(item.id)
            },
            optionShortcutIndex: isPopover ? shortcutIndex : nil,
            showOptionShortcut: isShortcutWindow || isOptionKeyDown,
            shortcutUsesCommand: settingsStore.useCommandForQuickCopy,
            onCopy: isShortcutWindow ? { closePopoverIfNeeded(restorePreviousApp: true) } : nil
        )
        .id(item.id)
        .onAppear {
            guard timelineItems != nil, let first = filteredItems.first, let last = filteredItems.last else { return }
            if item.id == first.id { loadNewerTimelinePage() }
            if item.id == last.id { loadOlderTimelinePage() }
        }
    }
    
    @ViewBuilder
    private var footerView: some View {
        if isPopover {
            footer
        }
    }

    /// The view to display when no items match the current search or filter.
    @ViewBuilder
    private var emptyStateView: some View {
        if isLoadingTimelineWindow {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading timeline …")
                    .font(.headline)
            }
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if shouldUseDatabaseQuery && isRunningQuery && filteredItems.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Filtering ...")
                    .font(.headline)
            }
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredItems.isEmpty && !SearchQuery.hasPendingFilter(in: searchText) {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 40))
                Text(noResultsMessage)
                    .font(.headline)
            }
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Provides a descriptive message for why no results are being shown.
    private var noResultsMessage: String {
        if !normalizedSearchText.isEmpty {
            if hasActiveFilters {
                return "No results for \"\(normalizedSearchText)\" with current filters"
            }
            return "No results for \"\(normalizedSearchText)\" found"
        }

        if hasActiveFilters {
            return "No items match current filters"
        }

        return "No Items Found"
    }

    private var footer: some View {
        HStack {
            if isSelectionMode {
                // Selection mode footer
                HStack(spacing: 12) {
                    Button(selectedItems.count == filteredItems.count ? "Deselect All" : "Select All") {
                        if selectedItems.count == filteredItems.count {
                            selectedItems.removeAll()
                        } else {
                            selectedItems = Set(filteredItems.map { $0.id })
                        }
                    }
                    .disabled(filteredItems.isEmpty)
                    .font(.caption)
                    
                    Text("\(selectedItems.count) of \(filteredItems.count) selected")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    Spacer()
                    
                    Button("Delete Selected", role: .destructive) {
                        deleteSelectedItems()
                    }
                    .disabled(selectedItems.isEmpty)
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                }
            } else {
                // Normal footer - call existing footer content
                normalFooterMenu
            }
        }
    }
    
    private var normalFooterMenu: some View {
        HStack {
            Text("\(historyStore.totalItemCount) items")
                .font(.caption)
                .foregroundColor(.secondary)

            Spacer()

            if !historyStore.isDemoMode {
                Menu {
                    Button("Open Main Window") {
                        openMainWindowFromPopoverMenu()
                    }
                    Divider()
                    Button("Import History...") {
                        historyStore.importHistory(settingsStore: settingsStore)
                    }
                    Button("Export History...") {
                        startExportHistory()
                    }
                    Divider()
                    Button("Quit Clipster", role: .destructive) {
                        NSApp.terminate(nil)
                    }
                } label: {
                    Image(systemName: "gearshape.fill")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 30)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar.opacity(0.5))
    }
}

// MARK: - Selection Mode Functions

extension ContentView {
    @ViewBuilder
    private var advancedFiltersView: some View {
        NavigationStack {
            Form {
                if isLoadingFilterMetadata {
                    Section {
                        HStack(spacing: 8) {
                            Spacer()
                            ProgressView()
                            Text("Loading filter metadata ...")
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("Pinned Filter") {
                    Toggle("Pinned only", isOn: $draftPinnedOnlyFilter)
                }

                Section("App Filter") {
                    if filterAppMetadata.isEmpty {
                        Text(isLoadingFilterMetadata ? "Loading app list ..." : "No app entries available yet.")
                            .foregroundColor(.secondary)
                    } else {
                        HStack {
                            Button("Select all apps") {
                                draftSelectedSourceApps = Set(filterAppMetadata)
                            }
                            .buttonStyle(.link)

                            Button("Clear app selection") {
                                draftSelectedSourceApps.removeAll()
                            }
                            .buttonStyle(.link)

                            Spacer()

                            Text("\(draftSelectedSourceApps.count) selected")
                                .foregroundColor(.secondary)
                        }

                        TextField("Search Apps", text: $draftAppSearchText)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)

                        let matchingApps = filterAppMetadata.filter {
                            draftAppSearchText.isEmpty || $0.localizedCaseInsensitiveContains(draftAppSearchText)
                        }

                        ScrollView {
                            if matchingApps.isEmpty {
                                Text("No matching apps")
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 8)
                            } else {
                                LazyVStack(alignment: .leading, spacing: 7) {
                                    ForEach(matchingApps, id: \.self) { appName in
                                        Toggle(
                                            appName,
                                            isOn: Binding(
                                                get: { draftSelectedSourceApps.contains(appName) },
                                                set: { isSelected in
                                                    if isSelected {
                                                        draftSelectedSourceApps.insert(appName)
                                                    } else {
                                                        draftSelectedSourceApps.remove(appName)
                                                    }
                                                }
                                            )
                                        )
                                        .toggleStyle(.checkbox)
                                        .padding(.vertical, 2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(height: max(40, min(CGFloat(matchingApps.count) * 34, 210)))
                        .padding(.top, 4)
                    }
                }

                Section("Date Range") {
                    Toggle("Enable date range filter", isOn: $draftUseDateRangeFilter)

                    if draftUseDateRangeFilter {
                        if let oldest = filterOldestDate, let newest = filterNewestDate {
                            DatePicker("Oldest date", selection: $draftStartDateFilter, in: oldest...newest, displayedComponents: [.date])
                            DatePicker("Newest date", selection: $draftEndDateFilter, in: oldest...newest, displayedComponents: [.date])
                        } else {
                            DatePicker("Oldest date", selection: $draftStartDateFilter, displayedComponents: [.date])
                            DatePicker("Newest date", selection: $draftEndDateFilter, displayedComponents: [.date])
                        }
                    }
                }

                Section("Text Length") {
                    Toggle("Enable text length filter", isOn: $draftUseTextLengthFilter)

                    if draftUseTextLengthFilter {
                        HStack {
                            Text("Minimum")
                            Spacer()
                            TextField("0", value: $draftMinTextLengthFilter, formatter: Self.integerFormatter)
                                .frame(width: 90)
                                .multilineTextAlignment(.trailing)
                                .textFieldStyle(.roundedBorder)
                        }

                        Toggle("Unlimited maximum", isOn: $draftUseUnlimitedMaxTextLengthFilter)

                        if !draftUseUnlimitedMaxTextLengthFilter {
                            HStack {
                                Text("Maximum")
                                Spacer()
                                TextField("1000", value: $draftMaxTextLengthFilter, formatter: Self.integerFormatter)
                                    .frame(width: 90)
                                    .multilineTextAlignment(.trailing)
                                    .textFieldStyle(.roundedBorder)
                            }
                        } else {
                            HStack {
                                Text("Maximum")
                                Spacer()
                                Text("Unlimited")
                                    .foregroundColor(.secondary)
                            }
                        }

                        Text("Only text entries are included when this filter is enabled.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 560, minHeight: 520)
            .navigationTitle("Filter")
            .onChange(of: draftMinTextLengthFilter) { _, _ in
                normalizeDraftTextLengthBounds()
            }
            .onChange(of: draftMaxTextLengthFilter) { _, _ in
                normalizeDraftTextLengthBounds()
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Reset") {
                    resetDraftFilters()
                }
                .help("Reset all filter options")
            }

            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") {
                    applyDraftFilters()
                }
                .disabled(isRunningQuery)
            }
        }
    }

    private func handleAutomaticQueryUpdate() {
        guard !suspendAutomaticQuery else { return }
        if SearchQuery.hasPendingFilter(in: searchText) {
            queryTask?.cancel()
            queryRequestID += 1
            isRunningQuery = false
            return
        }
        runQueryIfNeeded()
    }

    private func openAdvancedFiltersSheet() {
        draftSelectedSourceApps = selectedSourceApps
        draftPinnedOnlyFilter = pinnedOnlyFilter
        draftUseDateRangeFilter = useDateRangeFilter
        draftStartDateFilter = startDateFilter
        draftEndDateFilter = endDateFilter
        draftUseTextLengthFilter = useTextLengthFilter
        draftMinTextLengthFilter = minTextLengthFilter
        draftMaxTextLengthFilter = maxTextLengthFilter
        draftUseUnlimitedMaxTextLengthFilter = useUnlimitedMaxTextLengthFilter
        normalizeDraftTextLengthBounds()
        isShowingAdvancedFilters = true
        loadFilterMetadataForSheet()
    }

    private func loadFilterMetadataForSheet() {
        metadataTask?.cancel()
        metadataRequestID += 1
        let requestID = metadataRequestID
        isLoadingFilterMetadata = true

        metadataTask = Task {
            let metadata = await historyStore.loadFilterMetadataAsync()
            guard !Task.isCancelled, requestID == metadataRequestID else { return }
            filterAppMetadata = metadata.appNames
            filterOldestDate = metadata.oldestDate
            filterNewestDate = metadata.newestDate
            seedDraftDateRangeIfNeeded()
            isLoadingFilterMetadata = false
        }
    }

    private func seedDraftDateRangeIfNeeded() {
        guard let oldest = filterOldestDate, let newest = filterNewestDate else { return }

        if !draftUseDateRangeFilter {
            draftStartDateFilter = oldest
            draftEndDateFilter = newest
            return
        }

        if draftStartDateFilter < oldest {
            draftStartDateFilter = oldest
        } else if draftStartDateFilter > newest {
            draftStartDateFilter = newest
        }

        if draftEndDateFilter > newest {
            draftEndDateFilter = newest
        } else if draftEndDateFilter < oldest {
            draftEndDateFilter = oldest
        }
    }

    private func applyDraftFilters() {
        normalizeDraftTextLengthBounds()
        suspendAutomaticQuery = true
        selectedSourceApps = draftSelectedSourceApps
        pinnedOnlyFilter = draftPinnedOnlyFilter
        useDateRangeFilter = draftUseDateRangeFilter
        startDateFilter = draftStartDateFilter
        endDateFilter = draftEndDateFilter
        useTextLengthFilter = draftUseTextLengthFilter
        minTextLengthFilter = draftMinTextLengthFilter
        maxTextLengthFilter = draftMaxTextLengthFilter
        useUnlimitedMaxTextLengthFilter = draftUseUnlimitedMaxTextLengthFilter
        suspendAutomaticQuery = false
        isShowingAdvancedFilters = false
        runQueryIfNeeded()
    }

    private func resetDraftFilters() {
        draftSelectedSourceApps.removeAll()
        draftPinnedOnlyFilter = false
        draftUseDateRangeFilter = false
        if let oldest = filterOldestDate {
            draftStartDateFilter = oldest
        } else {
            draftStartDateFilter = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
        }
        if let newest = filterNewestDate {
            draftEndDateFilter = newest
        } else {
            draftEndDateFilter = Date()
        }
        draftUseTextLengthFilter = false
        draftMinTextLengthFilter = 0
        draftMaxTextLengthFilter = 1000
        draftUseUnlimitedMaxTextLengthFilter = false
    }

    private func exportFilteredItemsAsJSON() {
        guard !historyStore.isDemoMode else { return }
        guard shouldUseDatabaseQuery, !filteredItems.isEmpty else {
            return
        }

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.json]
        savePanel.canCreateDirectories = true
        savePanel.title = "Export Filtered Items"
        savePanel.message = "Save only the entries matching the current filter criteria."
        let timestamp = Self.filteredExportDateFormatter.string(from: Date())
        savePanel.nameFieldStringValue = "Clipster-Filtered-\(timestamp).json"

        guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else {
            return
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(filteredItems)

            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }

            try data.write(to: destinationURL, options: .atomic)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Filtered JSON Export Failed"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func toggleSourceAppFilter(_ appName: String) {
        if selectedSourceApps.contains(appName) {
            selectedSourceApps.remove(appName)
        } else {
            selectedSourceApps.insert(appName)
        }
    }

    private func resetFilters() {
        suspendAutomaticQuery = true
        selectedSourceApps.removeAll()
        searchTokens.removeAll()
        pinnedOnlyFilter = false
        useDateRangeFilter = false
        startDateFilter = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
        endDateFilter = Date()
        useTextLengthFilter = false
        minTextLengthFilter = 0
        maxTextLengthFilter = 1000
        useUnlimitedMaxTextLengthFilter = false
        suspendAutomaticQuery = false
        runQueryIfNeeded()
    }

    private func normalizeDraftTextLengthBounds() {
        if draftMinTextLengthFilter < 0 {
            draftMinTextLengthFilter = 0
        }

        if !draftUseUnlimitedMaxTextLengthFilter && draftMaxTextLengthFilter < draftMinTextLengthFilter {
            draftMaxTextLengthFilter = draftMinTextLengthFilter
        }
    }

    private func runQueryIfNeeded() {
        guard shouldUseDatabaseQuery else {
            queryTask?.cancel()
            queryRequestID += 1
            isRunningQuery = false
            queriedItems = []
            pruneSelectionToVisibleItems(in: filteredItems)
            return
        }

        queryTask?.cancel()
        queryRequestID += 1
        let requestID = queryRequestID
        let parsed = SearchQuery(searchTokens.map(\.expression).joined(separator: " "))
        let queryText = normalizedSearchText
        var sourceApps = selectedSourceApps
        if let app = parsed.app {
            let names = Set(filterAppMetadata + historyStore.items.compactMap(\.sourceAppName))
            let matches = Set(names.filter { $0.localizedCaseInsensitiveContains(app) })
            sourceApps = sourceApps.isEmpty ? matches : sourceApps.intersection(matches)
            if sourceApps.isEmpty { sourceApps = ["__clipster_no_matching_source_app__"] }
        }
        let pinnedOnly = pinnedOnlyFilter
        let useDateRange = useDateRangeFilter || parsed.dateRange != nil
        var startDate = startDateFilter
        var endDate = endDateFilter
        if let range = parsed.dateRange {
            if useDateRangeFilter {
                let calendar = Calendar.current
                let lower = max(calendar.startOfDay(for: min(startDate, endDate)), calendar.startOfDay(for: range.start))
                let upper = min(calendar.startOfDay(for: max(startDate, endDate)), calendar.startOfDay(for: range.end))
                if lower > upper { sourceApps = ["__clipster_no_matching_source_app__"] }
                startDate = lower
                endDate = upper
            } else {
                startDate = range.start
                endDate = range.end
            }
        }
        let useTextLength = useTextLengthFilter
        let minTextLength = minTextLengthFilter
        let maxTextLength = maxTextLengthFilter
        let useUnlimitedMaxTextLength = useUnlimitedMaxTextLengthFilter

        // Show matching preloaded clips immediately, then replace them with the complete database result.
        queriedItems = historyStore.cachedItemsMatching(
            matching: queryText,
            sourceAppNames: sourceApps,
            pinnedOnly: pinnedOnly,
            useDateRange: useDateRange,
            startDate: startDate,
            endDate: endDate,
            useTextLength: useTextLength,
            minTextLength: minTextLength,
            maxTextLength: maxTextLength,
            useUnlimitedMaxTextLength: useUnlimitedMaxTextLength
        ).sorted(by: Self.timelineOrder)
        isRunningQuery = true
        queryTask = Task {
            do { try await Task.sleep(nanoseconds: 120_000_000) }
            catch { return }
            guard !Task.isCancelled, requestID == queryRequestID else { return }
            let items = await historyStore.queryHistoryForFiltersAsync(
                searchText: queryText,
                sourceAppNames: sourceApps,
                pinnedOnly: pinnedOnly,
                useDateRange: useDateRange,
                startDate: startDate,
                endDate: endDate,
                useTextLength: useTextLength,
                minTextLength: minTextLength,
                maxTextLength: maxTextLength,
                useUnlimitedMaxTextLength: useUnlimitedMaxTextLength
            )
            guard !Task.isCancelled, requestID == queryRequestID else { return }
            queriedItems = items
            isRunningQuery = false
            pruneSelectionToVisibleItems(in: filteredItems)
        }
    }

    private func pruneSelectionToVisibleItems(in currentItems: [ClipboardItem]) {
        let visibleIDs = Set(currentItems.map(\.id))
        selectedItems = selectedItems.intersection(visibleIDs)
        if let lastSelectedItem, !visibleIDs.contains(lastSelectedItem) {
            self.lastSelectedItem = nil
        }
    }

    private func handleTimelineNavigation(_ request: TimelineNavigationCoordinator.Request) {
        guard timelineNavigation.request?.id == request.id else { return }
        timelineNavigation.consume(request)
        timelineTask?.cancel()
        queryTask?.cancel()
        timelineRequestID += 1
        let requestID = timelineRequestID

        searchText = ""
        resetFilters()
        timelineItems = []
        isLoadingTimelineWindow = true
        timelineScrollTarget = nil
        timelineListIdentity = UUID()
        hasNewerTimelineItems = true
        hasOlderTimelineItems = true
        isLoadingNewerTimelinePage = false
        isLoadingOlderTimelinePage = false

        timelineTask = Task {
            let items = await historyStore.loadTimelineWindowAsync(around: request.itemID)
            guard !Task.isCancelled, requestID == timelineRequestID else { return }
            isLoadingTimelineWindow = false
            timelineItems = items
            if items.contains(where: { $0.id == request.itemID }) {
                timelineScrollTarget = request.itemID
            } else {
                timelineItems = nil
            }
        }
    }

    private func loadNewerTimelinePage() {
        guard timelineItems != nil, hasNewerTimelineItems, !isLoadingNewerTimelinePage,
              let cursor = filteredItems.first else { return }
        isLoadingNewerTimelinePage = true
        let requestID = timelineRequestID

        Task {
            let page = await historyStore.loadTimelinePageAsync(newerThan: cursor)
            guard requestID == timelineRequestID else { return }
            isLoadingNewerTimelinePage = false
            hasNewerTimelineItems = page.count == 100
            guard !page.isEmpty else { return }
            let existingIDs = Set(filteredItems.map(\.id))
            timelineItems = (page.filter { !existingIDs.contains($0.id) } + filteredItems).sorted(by: Self.timelineOrder)
        }
    }

    private func loadOlderTimelinePage() {
        guard timelineItems != nil, hasOlderTimelineItems, !isLoadingOlderTimelinePage,
              let cursor = filteredItems.last else { return }
        isLoadingOlderTimelinePage = true
        let requestID = timelineRequestID

        Task {
            let page = await historyStore.loadTimelinePageAsync(olderThan: cursor)
            guard requestID == timelineRequestID else { return }
            isLoadingOlderTimelinePage = false
            hasOlderTimelineItems = page.count == 100
            guard !page.isEmpty else { return }
            let existingIDs = Set(filteredItems.map(\.id))
            timelineItems = (filteredItems + page.filter { !existingIDs.contains($0.id) }).sorted(by: Self.timelineOrder)
        }
    }

    private func openMainWindowFromPopoverMenu() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main-window")
        NSApp.activate(ignoringOtherApps: true)

        if isPopover {
            // Keep the old behavior from v2.3: open window first, then close the menu popover.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                MenuBarShortcutService.shared.closeHistoryWindow()
                for window in NSApp.windows where window.className.contains("MenuBarExtra") {
                    window.close()
                }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private func startExportHistory() {
        guard !historyStore.isDemoMode else { return }
        if isPopover {
            closePopoverIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                historyStore.exportHistory(settingsStore: settingsStore)
            }
            return
        }

        historyStore.exportHistory(settingsStore: settingsStore)
    }

    private func closePopoverIfNeeded(restorePreviousApp: Bool = false) {
        guard isPopover else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            MenuBarShortcutService.shared.closeHistoryWindow()
            for window in NSApp.windows where window.className.contains("MenuBarExtra") {
                window.close()
            }
            if restorePreviousApp { MenuBarShortcutService.shared.restorePreviousApp() }
        }
    }

    private func toggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedItems.removeAll()
            lastSelectedItem = nil
        }
    }
    
    private func handleItemSelection(_ itemId: UUID) {
        // Check if Shift key is held for range selection
        if NSEvent.modifierFlags.contains(.shift), let lastSelected = lastSelectedItem {
            selectRange(from: lastSelected, to: itemId)
        } else {
            // Normal toggle selection
            if selectedItems.contains(itemId) {
                selectedItems.remove(itemId)
            } else {
                selectedItems.insert(itemId)
            }
            lastSelectedItem = itemId
        }
    }
    
    private func selectRange(from startId: UUID, to endId: UUID) {
        // Find indices of start and end items in filtered list
        guard let startIndex = filteredItems.firstIndex(where: { $0.id == startId }),
              let endIndex = filteredItems.firstIndex(where: { $0.id == endId }) else {
            return
        }
        
        // Determine the range (handle both directions)
        let range = startIndex <= endIndex ? startIndex...endIndex : endIndex...startIndex
        
        // Select all items in the range
        for index in range {
            selectedItems.insert(filteredItems[index].id)
        }
    }
    
    private func deleteSelectedItems() {
        guard !historyStore.isDemoMode else { return }
        let itemsToDelete = historyStore.items.filter { selectedItems.contains($0.id) }
        for item in itemsToDelete {
            historyStore.removeItemAndCleanup(item, settingsStore: settingsStore)
        }
        selectedItems.removeAll()
        lastSelectedItem = nil
        
        // Exit selection mode if no items remain
        if historyStore.items.isEmpty {
            isSelectionMode = false
        }
    }

    private func installOptionShortcutMonitor() {
        guard isPopover, optionShortcutMonitor == nil else { return }
        isOptionKeyDown = NSEvent.modifierFlags.contains(settingsStore.useCommandForQuickCopy ? .command : .option)
        optionShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown]) { event in
            if event.type == .leftMouseDown {
                selectedSearchTokenID = nil
                return event
            }
            if isShortcutWindow && !MenuBarShortcutService.shared.isHistoryWindow(event.window) { return event }
            if event.type == .keyDown, searchFocused, event.window === NSApp.keyWindow {
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
                if modifiers.isEmpty, !searchSuggestions.isEmpty {
                    if event.keyCode == 125 {
                        selectedSuggestionIndex = min((selectedSuggestionIndex ?? -1) + 1, searchSuggestions.count - 1)
                        return nil
                    }
                    if event.keyCode == 126, let index = selectedSuggestionIndex {
                        selectedSuggestionIndex = max(index - 1, 0)
                        return nil
                    }
                    if (event.keyCode == 36 || event.keyCode == 76), let index = selectedSuggestionIndex, index < searchSuggestions.count {
                        acceptSuggestion(searchSuggestions[index])
                        return nil
                    }
                }
                if event.keyCode == 51, modifiers.isEmpty, searchText.isEmpty, let last = searchTokens.last {
                    // A held key must not remove multiple filters; require two distinct presses.
                    if !event.isARepeat {
                        if selectedSearchTokenID == last.id {
                            searchTokens.removeLast()
                            selectedSearchTokenID = nil
                        } else {
                            selectedSearchTokenID = last.id
                        }
                    }
                    return nil
                }
                selectedSearchTokenID = nil
            }
            if isShortcutWindow && event.type == .keyDown && event.keyCode == 53 {
                closePopoverIfNeeded(restorePreviousApp: true)
                return nil
            }
            let modifier: NSEvent.ModifierFlags = settingsStore.useCommandForQuickCopy ? .command : .option
            let otherModifier: NSEvent.ModifierFlags = settingsStore.useCommandForQuickCopy ? .option : .command
            let optionIsDown = event.modifierFlags.contains(modifier)
            DispatchQueue.main.async { isOptionKeyDown = optionIsDown }

            guard event.type == .keyDown,
                  optionIsDown,
                  !event.modifierFlags.contains(otherModifier),
                  !event.modifierFlags.contains(.control),
                  !event.modifierFlags.contains(.shift),
                  !historyStore.isDemoMode,
                  let index = Self.optionDigitIndex(for: event.keyCode),
                  index < optionShortcutItems.count else { return event }

            Self.copyItemToPasteboard(optionShortcutItems[index])
            closePopoverIfNeeded(restorePreviousApp: true)
            return nil
        }
    }

    private func removeOptionShortcutMonitor() {
        if let optionShortcutMonitor {
            NSEvent.removeMonitor(optionShortcutMonitor)
            self.optionShortcutMonitor = nil
        }
        isOptionKeyDown = false
    }

    private static func optionDigitIndex(for keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18: return 0 // 1
        case 19: return 1 // 2
        case 20: return 2 // 3
        case 21: return 3 // 4
        case 23: return 4 // 5
        case 22: return 5 // 6
        case 26: return 6 // 7
        case 28: return 7 // 8
        default: return nil
        }
    }

    private static func copyItemToPasteboard(_ item: ClipboardItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch item.content {
        case .text(let string):
            pasteboard.setString(string, forType: .string)
        case .fileURL(let url):
            pasteboard.writeObjects([url as NSURL])
        }
        NotificationCenter.default.post(
            name: .clipsterDidWritePasteboard,
            object: nil,
            userInfo: ["changeCount": pasteboard.changeCount]
        )
    }
}

private struct QuickAccessBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// Helper modifier to conditionally apply list styles without type mismatch
private struct ListStyleConditional: ViewModifier {
    let isPopover: Bool
    func body(content: Content) -> some View {
        if isPopover {
            content.listStyle(.inset)
        } else {
            content.listStyle(.sidebar)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        let settings = SettingsStore()
        let sampleStore = ClipboardHistoryStore(settingsStore: settings)
        sampleStore.items = ClipboardHistoryStore.createSampleData()
        return ContentView(isPopover: true)
            .environmentObject(sampleStore)
            .environmentObject(settings)
    }
}

private struct HistorySearchModifier: ViewModifier {
    @Binding var searchText: String
    @Binding var tokens: [SearchFilterToken]
    let enabled: Bool
    let suggestions: [SearchQuery.Suggestion]
    let accept: (SearchQuery.Suggestion) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $searchText, tokens: $tokens, prompt: "Search History") { token in
                Text(token.expression)
            }
            .searchSuggestions {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button(suggestion.label) { accept(suggestion) }
                }
            }
        }
        else { content }
    }
}
