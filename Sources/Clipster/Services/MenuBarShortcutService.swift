import AppKit
import Carbon
import SwiftUI

/// Owns the configurable hotkey and its history window.
final class MenuBarShortcutService: ObservableObject {
    static let shared = MenuBarShortcutService()
    private static let signature: OSType = 0x434C4D42
    private let defaultsKey = "menuBarShortcut"
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var monitor: Any?
    private var started = false
    private var historyPanel: NSPanel?
    private var makeHistoryContent: (() -> NSViewController)?
    private var previousApp: NSRunningApplication?
    private var workspaceObserver: NSObjectProtocol?
    @Published private(set) var shortcut: Shortcut?
    @Published var warning: String?
    @Published var isRecording = false
    @Published var openingFromShortcut = false

    struct Shortcut: Equatable {
        let keyCode: UInt32
        let modifiers: UInt32
        let display: String
    }

    private init() {
        if let value = UserDefaults.standard.dictionary(forKey: defaultsKey),
           let keyCode = value["keyCode"] as? Int,
           let modifiers = value["modifiers"] as? Int,
           let display = value["display"] as? String {
            shortcut = Shortcut(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers), display: display)
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self?.previousApp = app
        }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = app
        }
    }

    func start() {
        guard !started else { return }
        started = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            var identifier = EventHotKeyID()
            guard let event, let userData,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == MenuBarShortcutService.signature, identifier.id == 1 else { return OSStatus(eventNotHandledErr) }
            let service = Unmanaged<MenuBarShortcutService>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { service.openPopover() }
            return noErr
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr { warning = "Could not install the global shortcut handler (\(status))."; return }
        if let shortcut, !register(shortcut) { warning = "This shortcut could not be registered. It may be used by another app or macOS." }
    }

    func configureHistory<Content: View>(@ViewBuilder content: @escaping () -> Content) {
        makeHistoryContent = { NSHostingController(rootView: content()) }
    }

    private func openPopover() {
        guard let makeHistoryContent else {
            warning = "The history window is not ready yet."
            return
        }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = app
        }
        closeHistoryWindow()
        let panel = HistoryPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
                                 styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentViewController = makeHistoryContent()
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        historyPanel = panel
        warning = nil
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        // SwiftUI can resize its hosting window when it first lays out. Set the
        // final frame after that layout, using the visible screen coordinates.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, self.historyPanel === panel, let screen else { return }
            panel.contentView?.layoutSubtreeIfNeeded()
            let visible = screen.visibleFrame
            let width = min(480, visible.width)
            let height = min(600, visible.height)
            let desiredX = visible.minX + visible.width * 0.7 - width / 2
            let x = min(max(desiredX, visible.minX), visible.maxX - width)
            panel.setFrame(NSRect(x: x, y: visible.maxY - height, width: width, height: height), display: true)
        }
    }

    func isHistoryWindow(_ window: NSWindow?) -> Bool { window === historyPanel }
    func closeHistoryWindow() {
        historyPanel?.close()
        historyPanel = nil
    }

    func restorePreviousApp() {
        guard let app = previousApp, !app.isTerminated else { return }
        app.activate(options: [])
    }

    private func register(_ value: Shortcut) -> Bool {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(value.keyCode, value.modifiers, EventHotKeyID(signature: Self.signature, id: 1), GetApplicationEventTarget(), 0, &reference)
        guard status == noErr, let reference else { return false }
        hotKey = reference
        return true
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
    }

    func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        warning = nil
        unregister()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard event.type == .keyDown else { self.cancelRecording(); return event }
            if event.keyCode == 53 { self.cancelRecording(); return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard !flags.intersection([.command, .control, .option]).isEmpty,
                  let character = event.charactersIgnoringModifiers, !character.isEmpty,
                  event.keyCode != 54, event.keyCode != 55, event.keyCode != 56, event.keyCode != 57,
                  event.keyCode != 58, event.keyCode != 59, event.keyCode != 60, event.keyCode != 61, event.keyCode != 62 else {
                self.warning = "Use a key together with Command, Control or Option."
                return nil
            }
            var modifiers: UInt32 = 0
            var symbols = ""
            if flags.contains(.control) { modifiers |= UInt32(controlKey); symbols += "⌃" }
            if flags.contains(.option) { modifiers |= UInt32(optionKey); symbols += "⌥" }
            if flags.contains(.shift) { modifiers |= UInt32(shiftKey); symbols += "⇧" }
            if flags.contains(.command) { modifiers |= UInt32(cmdKey); symbols += "⌘" }
            let names: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 123: "←", 124: "→", 125: "↓", 126: "↑"]
            let candidate = Shortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers, display: symbols + (names[event.keyCode] ?? character.uppercased()))
            self.finishRecording(candidate)
            return nil
        }
    }

    private func finishRecording(_ candidate: Shortcut) {
        stopRecordingMonitor()
        if register(candidate) {
            shortcut = candidate
            UserDefaults.standard.set(["keyCode": Int(candidate.keyCode), "modifiers": Int(candidate.modifiers), "display": candidate.display], forKey: defaultsKey)
            warning = nil
        } else {
            if let shortcut { _ = register(shortcut) }
            warning = "This shortcut could not be registered. It may be used by another app or macOS."
        }
    }

    func cancelRecording() {
        guard isRecording else { return }
        stopRecordingMonitor()
        if let shortcut, !register(shortcut) { warning = "The previous shortcut could not be registered." }
    }

    private func stopRecordingMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        isRecording = false
    }

    func clearShortcut() {
        cancelRecording()
        unregister()
        shortcut = nil
        warning = nil
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

private final class HistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func resignKey() {
        super.resignKey()
        close()
    }
}
