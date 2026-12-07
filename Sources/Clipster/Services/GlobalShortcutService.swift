import AppKit
import ApplicationServices
import Carbon
import UserNotifications

/// A service that handles the global capture shortcut for Clipster.
///
/// Pressing ⌘⌃C saves the currently selected text of the frontmost application
/// as a new clip. The capture deliberately bypasses the minimum text length and
/// the app blacklist, and the item is stored like any other clipboard item.
class GlobalShortcutService {
    private let historyStore: ClipboardHistoryStore
    private let settingsStore: SettingsStore
    private var eventHandler: EventHandlerRef?
    private let pasteboard = NSPasteboard.general

    // Shortcut: Command + Control + C
    private let shortcutKeyCode: UInt32 = 8 // 'C' key
    private let shortcutModifiers: UInt32 = UInt32(cmdKey | controlKey)

    /// Serializes capture runs so a second press cannot interleave with an
    /// ongoing pasteboard snapshot/copy/restore sequence.
    private let captureQueue = DispatchQueue(label: "clipster.capture", qos: .userInitiated)

    /// Whether the system Accessibility prompt was already shown this session.
    private static var didPromptForAccessibility = false

    init(historyStore: ClipboardHistoryStore, settingsStore: SettingsStore) {
        self.historyStore = historyStore
        self.settingsStore = settingsStore
    }

    /// Starts monitoring for the global capture shortcut.
    func startMonitoring() {
        // Check if the shortcut is already in use by another app
        guard !isShortcutInUse() else {
            print("⚠️ Capture shortcut ⌘⌃C is already in use by another application")
            return
        }

        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        let hotKeyID = EventHotKeyID(signature: fourCharCodeFrom("CLPS"), id: 1)

        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcutKeyCode,
            shortcutModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        if status != noErr {
            print("❌ Failed to register capture shortcut: \(status)")
            return
        }

        // Install event handler
        let callback: EventHandlerUPP = { (_, event, userData) -> OSStatus in
            guard let userData = userData else { return OSStatus(eventNotHandledErr) }
            let service = Unmanaged<GlobalShortcutService>.fromOpaque(userData).takeUnretainedValue()
            service.handleShortcut()
            return noErr
        }

        let status2 = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )

        if status2 == noErr {
            print("✅ Capture shortcut ⌘⌃C registered successfully")
        } else {
            print("❌ Failed to install event handler: \(status2)")
        }
    }

    /// Stops monitoring for the global capture shortcut.
    func stopMonitoring() {
        if let handler = eventHandler {
            RemoveEventHandler(handler)
            eventHandler = nil
            print("✅ Capture shortcut unregistered")
        }
    }

    /// Handles the capture shortcut when pressed.
    private func handleShortcut() {
        // Reading the selection (and synthesizing a copy keystroke as fallback)
        // requires Accessibility access.
        guard AXIsProcessTrusted() else {
            requestAccessibilityPermissionOnce()
            return
        }

        let frontmostApp = NSWorkspace.shared.frontmostApplication

        // Preferred path: read the selection via the Accessibility API. It is
        // instantaneous and leaves the user's clipboard completely untouched.
        if let selectedText = selectedTextViaAccessibility(), !selectedText.isEmpty {
            store(text: selectedText, sourceApp: frontmostApp)
            return
        }

        // Fallback: synthesize ⌘C in the frontmost app, read the pasteboard and
        // restore the previous clipboard content afterwards.
        captureQueue.async {
            self.captureViaSynthesizedCopy(frontmostApp: frontmostApp)
        }
    }

    /// Saves the given text as a new clip, bypassing the minimum text length
    /// and the app blacklist.
    private func store(text: String, sourceApp: NSRunningApplication?) {
        let item = ClipboardItem(
            content: .text(text),
            sourceAppBundleIdentifier: sourceApp?.bundleIdentifier,
            sourceAppName: sourceApp?.localizedName,
            sourceWindowTitle: WindowTitleCaptureService.shared.title(for: sourceApp?.processIdentifier)
        )

        // Add item to history store on main thread
        DispatchQueue.main.async {
            self.historyStore.addItem(item)
            self.showCaptureNotification(sourceApp: sourceApp?.localizedName ?? "Unknown App")
        }
    }

    /// Reads the currently selected text of the frontmost app's focused element
    /// via the Accessibility API. Returns nil when the app does not expose it.
    private func selectedTextViaAccessibility() -> String? {
        let systemWide = AXUIElementCreateSystemWide()

        var focusedElement: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedElement)
        guard focusResult == .success, let focused = focusedElement else { return nil }
        let element = focused as! AXUIElement

        var selectedValue: CFTypeRef?
        let selectionResult = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedValue)
        guard selectionResult == .success, let text = selectedValue as? String else { return nil }
        return text
    }

    /// Captures the frontmost app's selection by synthesizing ⌘C and reading the
    /// pasteboard. The previous clipboard content is restored afterwards, so the
    /// capture does not disturb the user's clipboard.
    private func captureViaSynthesizedCopy(frontmostApp: NSRunningApplication?) {
        // Pause the clipboard monitor so it does not race us while we briefly
        // write the selection to the pasteboard.
        NotificationCenter.default.post(name: .clipsterPauseClipboardMonitoring, object: nil)
        defer {
            NotificationCenter.default.post(name: .clipsterResumeClipboardMonitoring, object: nil)
        }

        let snapshot = pasteboardSnapshot()
        let baselineChangeCount = mainThreadPasteboardChangeCount()

        // A combination different from the registered hotkey is posted on
        // purpose, so the synthesized events cannot re-trigger this shortcut.
        synthesizeCopyKeystroke()

        // Wait briefly for the frontmost app to write the selection.
        var selectionLanded = false
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            if mainThreadPasteboardChangeCount() != baselineChangeCount {
                selectionLanded = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        guard selectionLanded else {
            print("⚠️ Capture shortcut: frontmost app did not copy a selection to the pasteboard")
            return
        }

        // Store the freshly copied selection like any other clipboard item,
        // bypassing the minimum text length and the app blacklist.
        DispatchQueue.main.sync {
            self.captureCurrentClipboard()
        }

        // Restore the previous clipboard content and let the monitor ignore the
        // write we just made.
        let restoredChangeCount = restorePasteboard(from: snapshot)
        NotificationCenter.default.post(
            name: .clipsterDidWritePasteboard,
            object: nil,
            userInfo: ["changeCount": restoredChangeCount]
        )
    }

    /// Captures the current pasteboard content — the selection the frontmost app
    /// just copied — bypassing the app blacklist. Must run on the main thread.
    private func captureCurrentClipboard() {
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let sourceID = frontmostApp?.bundleIdentifier
        let sourceName = frontmostApp?.localizedName
        let sourceWindowTitle = WindowTitleCaptureService.shared.title(for: frontmostApp?.processIdentifier)
        var newItem: ClipboardItem?

        // Prioritize file URLs, then fall back to strings.
        if let fileURL = pasteboard.readObjects(forClasses: [NSURL.self], options: nil)?.first as? URL, fileURL.isFileURL {
            var attachmentData: Data?
            var isSymlinked = false
            var physicalFileName: String?

            // Check for special file type treatment
            if let specialTreatment = settingsStore.shouldApplySpecialTreatment(for: fileURL) {
                switch specialTreatment {
                case .saveNever:
                    // For manual capture, we'll still save it but note the restriction
                    print("ℹ️ Manually capturing file type that would normally be skipped: \(fileURL.pathExtension)")
                case .alwaysSymlink:
                    // Always symlink, regardless of size
                    isSymlinked = true
                }
            }

            // Apply normal size-based logic if not force-symlinked
            if !isSymlinked {
                if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                   let fileSize = attributes[.size] as? NSNumber {

                    let fileSizeBytes = fileSize.intValue
                    let limitBytes = settingsStore.getFileSizeLimitInBytes()

                    if fileSizeBytes <= limitBytes {
                        // File is within limit - either save physically or as base64
                        if let fileData = try? Data(contentsOf: fileURL) {
                            if settingsStore.usePhysicalFileStorage {
                                // Save physically and store filename
                                let itemID = UUID()
                                physicalFileName = settingsStore.saveFilePhysically(fileData, originalURL: fileURL, for: itemID)
                                // Create item with the predetermined ID
                                newItem = ClipboardItem(id: itemID, content: .fileURL(fileURL), sourceAppBundleIdentifier: sourceID, sourceAppName: sourceName, sourceWindowTitle: sourceWindowTitle, attachmentData: nil, isSymlinked: false, physicalFileName: physicalFileName)
                            } else {
                                // Save as base64 in JSON
                                attachmentData = fileData
                            }
                        }
                    } else if settingsStore.symlinkLargeFiles {
                        // File is too large but user wants symlinks
                        isSymlinked = true
                    }
                }
            }

            // Create item if not already created above
            if newItem == nil {
                newItem = ClipboardItem(content: .fileURL(fileURL), sourceAppBundleIdentifier: sourceID, sourceAppName: sourceName, sourceWindowTitle: sourceWindowTitle, attachmentData: attachmentData, isSymlinked: isSymlinked, physicalFileName: physicalFileName)
            }

        } else if let copiedString = pasteboard.string(forType: .string), !copiedString.isEmpty {
            newItem = ClipboardItem(content: .text(copiedString), sourceAppBundleIdentifier: sourceID, sourceAppName: sourceName, sourceWindowTitle: sourceWindowTitle)
        }

        // Add item to history store on main thread
        if let item = newItem {
            DispatchQueue.main.async {
                self.historyStore.addItem(item)
                self.showCaptureNotification(sourceApp: sourceName ?? "Unknown App")
            }
        }
    }

    /// Shows a brief notification that the selection was captured.
    private func showCaptureNotification(sourceApp: String) {
        // Use modern UserNotifications framework
        let content = UNMutableNotificationContent()
        content.title = "Clipster"
        content.body = "Captured selection from \(sourceApp)"
        content.sound = nil // Silent notification

        let request = UNNotificationRequest(
            identifier: "manual-capture-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Error showing notification: \(error)")
            }
        }
    }

    /// Posts a synthetic ⌘C keystroke to the frontmost application so it copies
    /// its current selection to the pasteboard.
    private func synthesizeCopyKeystroke() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let keyC = CGKeyCode(8) // kVK_ANSI_C

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: false)
        keyDown?.flags = [.maskCommand]
        keyUp?.flags = [.maskCommand]
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private struct PasteboardSnapshot {
        var dataByType: [NSPasteboard.PasteboardType: Data]
    }

    /// Reads the current pasteboard content so it can be restored later.
    private func pasteboardSnapshot() -> PasteboardSnapshot {
        DispatchQueue.main.sync {
            var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
            for type in pasteboard.types ?? [] {
                if let data = pasteboard.data(forType: type) {
                    dataByType[type] = data
                }
            }
            return PasteboardSnapshot(dataByType: dataByType)
        }
    }

    private func mainThreadPasteboardChangeCount() -> Int {
        DispatchQueue.main.sync { pasteboard.changeCount }
    }

    /// Writes the snapshot back to the pasteboard and returns the new changeCount.
    private func restorePasteboard(from snapshot: PasteboardSnapshot) -> Int {
        DispatchQueue.main.sync {
            if snapshot.dataByType.isEmpty {
                pasteboard.clearContents()
            } else {
                let item = NSPasteboardItem()
                for (type, data) in snapshot.dataByType {
                    item.setData(data, forType: type)
                }
                pasteboard.clearContents()
                pasteboard.writeObjects([item])
            }
            return pasteboard.changeCount
        }
    }

    /// Shows the system prompt to grant Clipster Accessibility access, once per
    /// session. Without it, neither reading the selection nor synthesizing ⌘C
    /// is possible.
    private func requestAccessibilityPermissionOnce() {
        guard !GlobalShortcutService.didPromptForAccessibility else {
            print("⚠️ Capture shortcut skipped: Accessibility permission not granted")
            return
        }
        GlobalShortcutService.didPromptForAccessibility = true

        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
        print("⚠️ Capture shortcut requires Accessibility permission — system prompt shown")
    }

    /// Checks if the shortcut combination is already in use by another application.
    private func isShortcutInUse() -> Bool {
        // This is a simplified check - in a real implementation, you might want to
        // check the system's shortcut registry more thoroughly
        return false
    }

    /// Helper function to create a four character code from a string.
    private func fourCharCodeFrom(_ string: String) -> FourCharCode {
        let data = string.data(using: .ascii) ?? Data()
        return data.withUnsafeBytes { bytes in
            guard bytes.count >= 4 else { return 0 }
            return bytes.load(as: FourCharCode.self)
        }
    }
}
