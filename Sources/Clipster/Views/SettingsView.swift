import SwiftUI

/// The main view for the application's settings window.
struct SettingsView: View {
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var historyStore: ClipboardHistoryStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("mcpEnabled") private var mcpEnabled = false
    @ObservedObject private var mcpServer = MCPServer.shared
    @ObservedObject private var menuBarShortcut = MenuBarShortcutService.shared
    @State private var selectedTab: SettingsTab = .general
    @State private var selection: Set<String> = []
    @State private var isShowingClearOptions: Bool = false
    @State private var hasScreenRecordingPermission = WindowTitleCaptureService.shared.hasScreenRecordingPermission
    
    private let debugLogger = DebugLogger.shared

    enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "General"
        case fileAttachments = "File Attachments"
        case blacklist = "Blacklist"
        case archive = "Archive"
        case advanced = "Advanced"
        case optionalFeatures = "Optional Features"
        
        var id: String { rawValue }
        
        var icon: String {
            switch self {
            case .general: return "gear"
            case .fileAttachments: return "doc.fill"
            case .blacklist: return "shield.fill"
            case .archive: return "archivebox.fill"
            case .advanced: return "wrench.and.screwdriver.fill"
            case .optionalFeatures: return "sparkles"
            }
        }
        
        var iconColor: Color {
            switch self {
            case .general: return .blue
            case .fileAttachments: return .green
            case .blacklist: return .red
            case .archive: return .purple
            case .advanced: return .orange
            case .optionalFeatures: return .purple
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            // Native sidebar with selectable category rows
            List(selection: $selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    HStack(spacing: 8) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(tab.iconColor)
                            .frame(width: 18)
                        Text(tab.rawValue)
                    }
                    .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .contentMargins(.top, 12, for: .scrollContent)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch selectedTab {
                case .general:
                    generalSettingsView()
                case .fileAttachments:
                    fileAttachmentsView()
                case .blacklist:
                    blacklistView()
                case .archive:
                    ArchiveView()
                        .onAppear {
                            DebugLogger.shared.logArchiveOperation("ArchiveView appeared in SettingsView")
                        }
                case .advanced:
                    advancedView()
                case .optionalFeatures:
                    optionalFeaturesView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .navigationTitle(selectedTab.rawValue)
        }
        .navigationSplitViewStyle(.balanced)
        .navigationSplitViewColumnWidth(min: 200, ideal: 210, max: 260)
        .frame(width: 840, height: 600)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onChange(of: selectedTab) { _, newValue in
            debugLogger.log("SettingsView tab changed to \(newValue)", level: .info)
            if newValue == .archive {
                debugLogger.logArchiveOperation("Archive tab selected", details: "About to show ArchiveView")
            }
            if newValue == .optionalFeatures { refreshScreenRecordingPermission() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { refreshScreenRecordingPermission() }
        }
        .sheet(isPresented: $isShowingClearOptions) {
            ClearHistoryOptionsView(historyStore: historyStore, settingsStore: settings)
                .presentationDetents([.height(520), .large])
                .presentationDragIndicator(.visible)
        }
        // Avoid any implicit animations on tab switching (mitigates UI hangs on Sequoia)
        .animation(nil, value: selectedTab)
        .transaction { txn in txn.animation = nil }
        .onDisappear { menuBarShortcut.cancelRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            menuBarShortcut.cancelRecording()
        }
    }
    
    @ViewBuilder
    private func generalSettingsView() -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(title: "Startup Behavior") {
                    VStack(alignment: .leading, spacing: 14) {
                        toggleRow(
                            title: "Launch at Login (Menu Bar only)",
                            subtitle: "Start Clipster automatically at login as a Menu Bar app.",
                            isOn: $settings.launchAtLogin
                        )

                        toggleRow(
                            title: "Open main window on launch",
                            subtitle: "Automatically show the Clipster window when the app starts",
                            isOn: $settings.startWithMainWindow
                        )
                        
                        toggleRow(
                            title: "Menu Bar click opens main window",
                            subtitle: "Click the menu bar icon to open the main window instead of the popover",
                            isOn: $settings.menuBarClickOpensMainWindow
                        )
                    }
                }
                
                settingsSection(title: "Keyboard Shortcuts") {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Open Quick Access")
                                Spacer()
                                Button(menuBarShortcut.isRecording ? "Press shortcut…" : (menuBarShortcut.shortcut?.display ?? "Record shortcut")) {
                                    menuBarShortcut.beginRecording()
                                }
                                .frame(minWidth: 120)
                                if menuBarShortcut.shortcut != nil {
                                    Button("Clear") { menuBarShortcut.clearShortcut() }
                                        .disabled(menuBarShortcut.isRecording)
                                }
                            }
                            Text("Set a global shortcut to open Quick Access. Press Escape or click elsewhere to cancel recording.")
                                .font(.caption).foregroundColor(.secondary)
                            if let warning = menuBarShortcut.warning {
                                Text(warning).font(.caption).foregroundColor(.orange)
                            }
                        }
                        toggleRow(
                            title: "Use Command for quick copy",
                            subtitle: "Use ⌘1–⌘8 instead of ⌥1–⌥8 in Quick Access. The menu bar uses the same modifier for its first seven items.",
                            isOn: $settings.useCommandForQuickCopy
                        )
                        toggleRow(
                            title: "Enable force capture shortcut",
                            subtitle: "Press ⌘⌃C to save the current clipboard content as a new clip, bypassing blacklisted apps and the minimum text length.",
                            isOn: $settings.enableGlobalShortcut
                        )

                        if settings.enableGlobalShortcut {
                            infoBox(text: "Force capture stores the current clipboard content just like a normal copy — with no minimum length check and even from blacklisted apps.")
                        }
                    }
                }
                
                settingsSection(title: "Text Content") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text("Minimum text length")
                            Spacer()
                            TextField("Characters", value: $settings.minTextLength, formatter: NumberFormatter())
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 80)
                            
                            Text("characters")
                                .foregroundColor(.secondary)
                        }
                        
                        Text("Only save text clips with at least this many characters. Set to 1 to save all text.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(20)
        }
    }
    
    @ViewBuilder
    private func fileAttachmentsView() -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(title: "Size Limits") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text("Maximum file size")
                            Spacer()
                            
                            TextField("Size", value: $settings.maxFileSize, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)
                            
                            Picker("Unit", selection: $settings.fileSizeUnit) {
                                ForEach(SettingsStore.FileSizeUnit.allCases, id: \.self) { unit in
                                    Text(unit.displayName).tag(unit)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 120)
                            .onChange(of: settings.fileSizeUnit) { _, newUnit in
                                settings.maxFileSize = settings.convertFileSize(to: newUnit)
                            }
                        }
                        
                        infoBox(text: "Current limit: \(formatFileSize(bytes: settings.getFileSizeLimitInBytes()))")
                    }
                }
                
                settingsSection(title: "Large File Handling") {
                    VStack(alignment: .leading, spacing: 14) {
                        toggleRow(
                            title: "Create symbolic links for large files",
                            subtitle: "Files larger than the limit will be referenced by path instead of stored as data. Preview and drag & drop will still work.",
                            isOn: $settings.symlinkLargeFiles
                        )
                        
                        toggleRow(
                            title: "Store files physically on disk",
                            subtitle: "Files will be saved in the Application Support directory instead of being embedded as base64. When exporting, a zip file will be created containing both the JSON and the files.",
                            isOn: $settings.usePhysicalFileStorage
                        )
                    }
                }
                
                settingsSection(title: "File Type Rules") {
                    FileTypeRulesView(settingsStore: settings)
                }
            }
            .padding(20)
        }
    }
    
    @ViewBuilder
    private func blacklistView() -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(title: "Blacklisted Applications") {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Clipster will ignore any items copied from these applications")
                            .font(.subheadline)
                            .foregroundColor(.secondary)

                        List(selection: $selection) {
                            ForEach(settings.blacklistedAppIdentifiers, id: \.self) { id in
                                HStack(spacing: 12) {
                                    Image(systemName: "app.fill")
                                        .foregroundColor(.secondary)
                                        .frame(width: 20)
                                    Text(id)
                                        .font(.system(.body, design: .monospaced))
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .frame(minHeight: 200, maxHeight: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
                        )
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                            handleDrop(providers: providers)
                        }

                        HStack {
                            Button(action: addApp) {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle.fill")
                                    Text("Add Application")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            
                            Button(action: removeSelectedApp) {
                                HStack(spacing: 8) {
                                    Image(systemName: "minus.circle.fill")
                                    Text("Remove Selected")
                                }
                            }
                            .disabled(selection.isEmpty)
                            .buttonStyle(.bordered)
                            
                            Spacer()
                        }
                        
                        infoBox(text: "Drag & drop .app files from Finder or use the Add button to browse")
                    }
                }
            }
            .padding(20)
        }
    }
    
    @ViewBuilder
    private func advancedView() -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(title: "Data Management") {
                    VStack(spacing: 16) {
                        advancedSettingRow(
                            icon: "folder.circle.fill",
                            iconColor: .blue,
                            title: "Open Data Directory",
                            description: "View Clipster's configuration and history files",
                            buttonTitle: "Open in Finder"
                        ) {
                            // Open Clipster support directory
                            if let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                                let clipsterURL = appSupportURL.appendingPathComponent("Clipster")
                                NSWorkspace.shared.open(clipsterURL)
                            }
                        }
                        
                        advancedSettingRow(
                            icon: "square.and.arrow.up.fill",
                            iconColor: .green,
                            title: "Export History",
                            description: "Create a full ZIP backup (SQLite DB, settings, attachments)",
                            buttonTitle: "Export"
                        ) {
                            historyStore.exportHistory(settingsStore: settings)
                        }
                        
                        advancedSettingRow(
                            icon: "square.and.arrow.down.fill",
                            iconColor: .orange,
                            title: "Import History",
                            description: "Restore a full Clipster ZIP backup or merge it with existing data",
                            buttonTitle: "Import"
                        ) {
                            historyStore.importHistory(settingsStore: settings)
                        }
                        
                        advancedSettingRow(
                            icon: "trash.fill",
                            iconColor: .red,
                            title: "Clear History",
                            description: "Selectively delete clipboard items by time range or application",
                            buttonTitle: "Clear..."
                        ) {
                            isShowingClearOptions = true
                        }
                        
                        advancedSettingRow(
                            icon: "pin.slash.fill",
                            iconColor: .orange,
                            title: "Unpin All Clips",
                            description: "Remove pin status from all pinned clipboard items",
                            buttonTitle: "Unpin All"
                        ) {
                            historyStore.unpinAllItems()
                        }
                    }
                }
                
                settingsSection(title: "History Loading") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text("Initial recent items to load")
                            Spacer()
                            
                            Stepper(value: $settings.recentUnpinnedInitialLoadLimit, in: 50...5000, step: 50) {
                                Text("\(settings.recentUnpinnedInitialLoadLimit) items")
                            }
                            .fixedSize()
                            
                            Button("Apply and Reload") {
                                historyStore.refreshInitialLoad()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Text("Loads all pinned items plus this many most recent unpinned items. Searching still covers your full history.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                settingsSection(title: "Configuration") {
                    VStack(spacing: 16) {
                        advancedSettingRow(
                            icon: "doc.text.fill",
                            iconColor: .green,
                            title: "Settings Storage",
                            description: "Settings are stored in a property list file",
                            buttonTitle: nil
                        ) { }
                    }
                }
                
                settingsSection(title: "Application Info") {
                    VStack(spacing: 16) {
                        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "N/A"
                        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "N/A"
                        
                        infoRow(label: "Version", value: "\(version) (Build \(build))")
                        infoRow(label: "Data Directory", value: settings.getSettingsFileLocation().replacingOccurrences(of: "/settings.plist", with: ""))
                        infoRow(label: "File Size Limit", value: formatFileSize(bytes: settings.getFileSizeLimitInBytes()))
                        infoRow(label: "Symlink Mode", value: settings.symlinkLargeFiles ? "Enabled" : "Disabled")
                    }
                }
            }
            .padding(20)
        }
        .animation(nil, value: settings.recentUnpinnedInitialLoadLimit)
    }

    @ViewBuilder
    private func optionalFeaturesView() -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(title: "MCP Server") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Enable local MCP server", isOn: $mcpEnabled)
                        Text("Allows authorized local MCP clients to read clipboard history, which may contain sensitive information.").font(.caption).foregroundColor(.secondary)
                        if mcpEnabled {
                            Text("Status: \(mcpServer.status)")
                            if let endpoint = mcpServer.endpoint {
                                Text("Endpoint: \(endpoint)").textSelection(.enabled)
                            }
                            Text("Bearer token: \(mcpServer.token)").textSelection(.enabled).font(.caption)
                        }
                    }
                }
                settingsSection(title: "Window Titles — Coming Soon") {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Clipster can optionally save the title of the window a clip came from. This may help identify browser pages and documents. Window titles are not currently shown or searchable in Clipster.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)

                        HStack(spacing: 10) {
                            Image(systemName: hasScreenRecordingPermission ? "checkmark.circle.fill" : "lock.fill")
                                .foregroundStyle(hasScreenRecordingPermission ? Color.green : Color.secondary)
                            Text(hasScreenRecordingPermission ? "Screen Recording permission is enabled" : "Screen Recording permission is not enabled")
                                .font(.body.weight(.medium))
                            Spacer()
                        }

                        Text("macOS requires Screen Recording permission to provide other apps’ window titles. Clipster only reads window metadata; it does not capture screen images. If Clipster is not listed in System Settings, use the add button there to select it. Without permission, clips continue to be captured normally and their window title is left empty.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        if !hasScreenRecordingPermission {
                            Button("Open Screen Recording Settings") {
                                WindowTitleCaptureService.shared.openScreenRecordingSettings()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(20)
        }
        .onAppear(perform: refreshScreenRecordingPermission)
    }

    private func refreshScreenRecordingPermission() {
        hasScreenRecordingPermission = WindowTitleCaptureService.shared.hasScreenRecordingPermission
    }
    
    // MARK: - Helper Views
    
    /// Native settings row: label on the left, switch on the right.
    private func toggleRow(title: String, subtitle: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            
            Spacer(minLength: 24)
            
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
        }
    }
    
    @ViewBuilder
    private func settingsSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
            
            content()
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
                )
        }
    }
    
    @ViewBuilder
    private func advancedSettingRow(
        icon: String,
        iconColor: Color,
        title: String,
        description: String,
        buttonTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .foregroundColor(iconColor)
                .font(.title2)
                .frame(width: 32)
            
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .fontWeight(.medium)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            if let buttonTitle = buttonTitle {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
    
    @ViewBuilder
    private func infoBox(text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .foregroundColor(.secondary)
                .font(.caption)
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
    
    @ViewBuilder
    private func warningBox(title: String, message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.title3)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .fontWeight(.medium)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
        }
        .padding(16)
        .background(Color.orange.opacity(0.1))
        .cornerRadius(8)
    }
    
    @ViewBuilder
    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.body)
                .fontWeight(.medium)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.vertical, 4)
    }
    
    private func formatFileSize(bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
    
    // MARK: - Actions
    
    private func addApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application] // Only allow .app files
        panel.directoryURL = URL(fileURLWithPath: "/Applications") // Start in Applications folder

        if panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let id = bundle.bundleIdentifier {
            settings.add(bundleIdentifier: id)
        }
    }

    private func removeSelectedApp() {
        settings.blacklistedAppIdentifiers.removeAll { selection.contains($0) }
        selection.removeAll()
    }
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier("public.file-url") {
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    guard let url = url, url.pathExtension == "app" else { return }
                    
                    DispatchQueue.main.async {
                        if let bundle = Bundle(url: url), let id = bundle.bundleIdentifier {
                            settings.add(bundleIdentifier: id)
                        }
                    }
                }
            }
        }
        return true
    }
}
