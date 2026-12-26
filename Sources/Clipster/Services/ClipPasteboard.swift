import AppKit

enum ClipPasteboard {
    @MainActor
    static func copy(_ item: ClipboardItem, historyStore: ClipboardHistoryStore, settingsStore: SettingsStore) -> Bool {
        let contents: NSPasteboardWriting
        switch item.content {
        case .text(let text):
            contents = text as NSString
        case .fileURL(let original):
            do {
                contents = try fileURL(
                    original: original,
                    storedURL: item.physicalFileName.flatMap { settingsStore.storedAttachmentURL(filename: $0) },
                    inlineData: { historyStore.fileData(for: item) },
                    temporaryDirectory: FileManager.default.temporaryDirectory
                ) as NSURL
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
                return false
            }
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([contents]) else { return false }
        NotificationCenter.default.post(
            name: .clipsterDidWritePasteboard,
            object: nil,
            userInfo: ["changeCount": pasteboard.changeCount]
        )
        return true
    }

    static func fileURL(
        original: URL,
        storedURL: URL?,
        inlineData: () -> Data?,
        temporaryDirectory: URL
    ) throws -> URL {
        let fileManager = FileManager.default
        let storedFile = storedURL.flatMap { fileManager.isReadableFile(atPath: $0.path) ? $0 : nil }
        let data = storedFile == nil ? inlineData() : nil
        guard storedFile != nil || data != nil else {
            guard fileManager.fileExists(atPath: original.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: original])
            }
            return original
        }

        let directory = temporaryDirectory.appendingPathComponent("Clipster-Copy-\(UUID().uuidString)", isDirectory: true)
        let destination = directory.appendingPathComponent(original.lastPathComponent, isDirectory: false)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        do {
            if let storedFile {
                try fileManager.copyItem(at: storedFile, to: destination)
            } else if let data {
                try data.write(to: destination, options: .atomic)
            }
            return destination
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
    }
}
