import Foundation

enum DemoClipFactory {
    static func makeClips(now: Date = Date()) -> [ClipboardItem] {
        let examples: [(appName: String, bundleID: String, windowTitle: String, text: String, isPinned: Bool)] = [
            (
                "Google Chrome", "com.google.Chrome", "SwiftUI Documentation",
                "https://developer.apple.com/documentation/swiftui",
                false
            ),
            (
                "Google Chrome", "com.google.Chrome", "Project Notes",
                "A good interface should make the next step obvious and keep the details out of the way.",
                false
            ),
            (
                "Microsoft Word", "com.microsoft.Word", "Project Brief",
                "The goal is to make everyday work feel simple, clear, and dependable. We will review the first draft on Thursday.",
                true
            ),
            (
                "Microsoft Word", "com.microsoft.Word", "Meeting Notes",
                "Next steps: share the revised outline, confirm the launch date, and collect feedback from the design team.",
                false
            ),
            (
                "VS Code", "com.microsoft.VSCode", "ClipboardStore.swift",
                "func recentItems(limit: Int) -> [ClipboardItem] {\n    items.sorted { $0.timestamp > $1.timestamp }.prefix(limit).map { $0 }\n}",
                false
            ),
            (
                "VS Code", "com.microsoft.VSCode", "formatDate.ts",
                "export function formatDate(date: Date): string {\n  return new Intl.DateTimeFormat('en-US', { dateStyle: 'medium' }).format(date);\n}",
                true
            ),
            (
                "Terminal", "com.apple.Terminal", "zsh",
                "git status --short --branch",
                false
            ),
            (
                "Terminal", "com.apple.Terminal", "Build output",
                "Build complete! (8.42s)\n\n[8/8] Linking Clipster\nBuild succeeded.",
                false
            ),
            (
                "TextEdit", "com.apple.TextEdit", "Weekend List",
                "Pick up coffee beans\nWater the plants\nRead a few chapters\nCall Alex",
                false
            ),
            (
                "TextEdit", "com.apple.TextEdit", "Draft",
                "The morning light came through the kitchen window, and for a moment the whole room felt quiet enough to think.",
                false
            )
        ]

        return examples.map { example in
            ClipboardItem(
                content: .text(example.text),
                timestamp: now.addingTimeInterval(-TimeInterval.random(in: 0...(14 * 24 * 60 * 60))),
                isPinned: example.isPinned,
                sourceAppBundleIdentifier: example.bundleID,
                sourceAppName: example.appName,
                sourceWindowTitle: example.windowTitle
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
    }
}
