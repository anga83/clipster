import SwiftUI
import QuickLook

/// A view that displays a single row in the clipboard history list.
struct ClipboardItemRowView: View {
    let item: ClipboardItem
    let isReadOnly: Bool
    let deleteAction: () -> Void
    let showInTimelineAction: (() -> Void)?
    let isSelectionMode: Bool
    let isSelected: Bool
    let onSelectionToggle: () -> Void
    var optionShortcutIndex: Int? = nil
    var showOptionShortcut = false
    var shortcutUsesCommand = false
    var onCopy: (() -> Void)? = nil
    
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var historyStore: ClipboardHistoryStore

    @State private var isHovering = false
    @State private var quickLookURL: URL?
    @State private var formattedError: String?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return formatter
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Selection button (only shown in selection mode)
            if isSelectionMode {
                Button(action: onSelectionToggle) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundColor(isSelected ? .accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }
            
            // Content
            VStack(alignment: .leading, spacing: 6) {
                switch item.content {
                case .text(let text):
                    Text(text)
                        .lineLimit(2)
                        .font(.body)
                case .fileURL(let url):
                    HStack {
                        if item.isSymlinked {
                            Image(systemName: "link")
                                .foregroundColor(.primary)
                        } else if item.hasFileData {
                            Image(systemName: "doc.fill")
                                .foregroundColor(.primary)
                        } else {
                            Image(systemName: "doc")
                        }
                        Text(url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.body)
                    }
                }

                HStack {
                    // We can use the bundle ID later to fetch the actual app icon.
                    Image(systemName: "app.badge")
                    Text(item.sourceAppName ?? "Unknown App")
                    Text("•")
                    Text(Self.timeFormatter.string(from: item.timestamp))
                    if item.hasFileData || item.isSymlinked {
                        Text("•")
                        if item.isSymlinked {
                            Image(systemName: "link")
                                .foregroundColor(.white)
                        } else {
                            Image(systemName: "paperclip")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            if showOptionShortcut, let optionShortcutIndex {
                HStack(spacing: 3) {
                    Image(systemName: shortcutUsesCommand ? "command" : "option")
                    Text("\(optionShortcutIndex + 1)")
                }
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .padding(.top, 3)
            }

            // Pin Icon
            if item.isPinned {
                Image(systemName: "pin.fill")
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            }
        }
        .padding(10)
        .background(isHovering ? Color.primary.opacity(0.1) : Color.clear)
        .cornerRadius(8)
        .onHover { hovering in
            isHovering = hovering
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isReadOnly else { return }
            print("🔴 DEBUG: Item tapped - ID: \(item.id)")
            copyItemToClipboard()
        }
        .contextMenu {
            if !isReadOnly {
                contextMenuItems()
            }
        }
        .quickLookPreview($quickLookURL)
        .alert("Unable to handle formatted text", isPresented: Binding(
            get: { formattedError != nil }, set: { if !$0 { formattedError = nil } }
        )) { Button("OK") { formattedError = nil } } message: { Text(formattedError ?? "") }
    }

    @ViewBuilder
    private func contextMenuItems() -> some View {
        Button("Copy", action: {
            print("🔴 DEBUG: Copy button tapped")
            copyItemToClipboard()
        })
        .keyboardShortcut("c", modifiers: .command)

        if item.formattedContent != nil {
            Button("Copy formatted") {
                copyFormattedItemToClipboard()
            }
            Button("Show formatted text") {
                showFormattedText()
            }
            if let data = item.formattedContent, FormattedClip.isHTML(data) {
                Button("Save formatted text…") {
                    saveFormattedHTML(data)
                }
            }
        }

        if case .text(let text) = item.content {
            Button("Show full text") {
                print("🔴 DEBUG: Show full text button tapped")
                previewTextInQuickLook(text: text)
            }
        }

        if case .fileURL(let url) = item.content {
            Button("Quick Look") {
                print("🔴 DEBUG: Quick Look button tapped")
                previewInQuickLook(url: url)
            }
            .keyboardShortcut(.space)

            Button("Open") {
                print("🔴 DEBUG: Open button tapped")
                NSWorkspace.shared.open(url)
            }
            .keyboardShortcut(.return, modifiers: [])
        }

        Divider()

        Button(item.isPinned ? "Unpin" : "Pin") {
            print("🔴 DEBUG: Pin/Unpin button tapped, current state: \(item.isPinned)")
            historyStore.togglePin(for: item)
        }
        .keyboardShortcut("p", modifiers: .command)

        Button("Delete", role: .destructive, action: {
            print("🔴 DEBUG: Delete button tapped")
            deleteAction()
        })
        .keyboardShortcut(.delete, modifiers: [])

        if let showInTimelineAction {
            Divider()
            Button("Show in Timeline", action: showInTimelineAction)
        }
    }

    private func copyItemToClipboard() {
        guard !isReadOnly else { return }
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
        onCopy?()
    }

    private func copyFormattedItemToClipboard() {
        guard !isReadOnly else { return }
        guard case .text(let string) = item.content, let formattedData = item.formattedContent else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        pasteboard.setData(FormattedClip.payload(formattedData), forType: FormattedClip.isHTML(formattedData) ? .html : .rtf)
        NotificationCenter.default.post(
            name: .clipsterDidWritePasteboard,
            object: nil,
            userInfo: ["changeCount": pasteboard.changeCount]
        )
        onCopy?()
    }
    
    private func showFormattedText() {
        guard let data = item.formattedContent else { return }
        let ext = FormattedClip.isHTML(data) ? "html" : "rtf"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipster-formatted-\(item.id.uuidString).\(ext)")
        do {
            try FormattedClip.payload(data).write(to: url, options: .atomic)
            quickLookURL = url
        } catch {
            formattedError = error.localizedDescription
        }
    }

    private func saveFormattedHTML(_ data: Data) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = "Clip.html"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FormattedClip.payload(data).write(to: url, options: .atomic)
        } catch {
            formattedError = error.localizedDescription
        }
    }

    private func createTemporaryFileProvider(url: URL, data: Data) -> NSItemProvider {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        
        do {
            try data.write(to: tempURL)
            return NSItemProvider(object: tempURL as NSURL)
        } catch {
            // Fallback to text representation if file creation fails
            return NSItemProvider(object: url.path as NSString)
        }
    }
    
    private func previewInQuickLook(url: URL) {
        var previewURL = url
        
        // If we have file data (physical or inline), create a temporary file for QuickLook
        if let fileData = item.getFileData(using: settingsStore) {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            do {
                try fileData.write(to: tempURL)
                previewURL = tempURL
            } catch {
                print("Error creating temporary file for QuickLook: \(error)")
            }
        }
        
        quickLookURL = previewURL
    }

    private func previewTextInQuickLook(text: String) {
        let sanitizedName = item.id.uuidString.replacingOccurrences(of: "-", with: "")
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipster-text-\(sanitizedName).txt")

        do {
            try text.write(to: tempURL, atomically: true, encoding: .utf8)
            quickLookURL = tempURL
        } catch {
            print("Error creating temporary text file for QuickLook: \(error)")
        }
    }
    
    private func createFileProviderForSymlink(url: URL) -> NSItemProvider {
        // For symlinked files, we want to copy the actual file content, not move the original
        // Check if the file exists at the symlinked path
        guard FileManager.default.fileExists(atPath: url.path) else {
            // If file doesn't exist, fallback to text representation
            return NSItemProvider(object: "File not found: \(url.path)" as NSString)
        }
        
        // Read the file data and create a temporary copy for drag & drop
        do {
            let fileData = try Data(contentsOf: url)
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try fileData.write(to: tempURL)
            
            // Return the temporary file URL - this will be copied, not moved
            return NSItemProvider(object: tempURL as NSURL)
        } catch {
            print("Error creating file provider for symlink: \(error)")
            // Fallback to text representation
            return NSItemProvider(object: "Error reading symlinked file: \(url.lastPathComponent)" as NSString)
        }
    }
}
