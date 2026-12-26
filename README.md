# Clipster

Clipster is a lightweight, native macOS menu bar app built in Swift that keeps a searchable history of everything you copy — text and files — right in your menu bar. Use the popover for quick access or open the main window to search, filter and manage your history. Free and open source, with all data staying local on your Mac.

![Screenshot](./.github/demo.jpeg)

## Features

- Keeps a local history of copied text and file URLs.
- Search and filter clips by text, source app, date, length and pinned status. Ordinary text searches immediately. To add a filter, type `app:Safari` or `datum:heute` followed by a space; the completed filter appears as a removable token. In the menu bar and Quick Access, press Backspace twice in an empty search field to select and remove the last token. Relative dates can be entered directly, for example `date:last three months ` or `datum:älter als 2 wochen `. Use quotes for app names containing spaces, for example `app:"Visual Studio Code" `. Month names such as `datum:januar ` refer to the current year. Until a valid filter and its trailing space are entered, the previous results remain visible. Matching preloaded clips appear immediately while the full history is searched in the background. App names match case-insensitively and can be partial.
- While entering `app:`, `date:`, or `datum:`, choose a suggested value with the arrow keys and Return, or keep typing. App suggestions use the most frequent matching apps in the loaded history; date suggestions include relative days, weeks, and months.
- Jump from a search result to its chronological position in the main timeline, with nearby clips loaded on demand.
- Click a clip to copy its plain text. For clips with rich text, choose **Copy formatted** from the context menu to preserve formatting such as colors, bold and italics. HTML clips also retain links; use **Show formatted text** to preview them or **Save formatted text…** to export HTML.
- Pin useful clips, preview or open file clips, and drag items into other apps.
- Recover recently deleted clips from the Archive and choose how long archived text and file attachments are retained.
- Set a minimum text length, manage apps excluded from monitoring, and configure how file attachments are stored.
- Export a ZIP backup of your database, settings and stored attachments, then restore it or merge its clips with existing history.
- Optionally capture the current clipboard with **⌘⌃C**, including from an app on the blacklist.
- In Settings → General → Keyboard Shortcuts, record a global shortcut to open Quick Access. Its search field is focused automatically; press **⌥1** through **⌥8** to copy a displayed clip, or Escape to close the window. Quick Access closes when it loses focus. The same settings let you use Command instead of Option for quick copy. In the menu bar popover, hold the chosen modifier to show shortcuts for the first seven clips.

## Requirements

- macOS 15 or later
- Apple Silicon (arm64) Mac

## Install

1. Download the latest `Clipster-<version>.dmg` from [GitHub Releases](https://github.com/anga83/clipster/releases/latest).
2. Open the DMG and drag `Clipster.app` to Applications.
3. Eject the mounted disk image and launch Clipster from Applications.

The release DMG is currently unsigned. macOS may ask you to confirm the first launch in **System Settings → Privacy & Security**.

Clipster adds a paperclip icon to the menu bar. Click it to open your clipboard history. Enable **Menu Bar click opens main window** in Settings if you prefer the full window.

## MCP server

See [mcp.md](mcp.md) for client setup and example requests.

Enable **MCP Server** in Settings → Optional Features to let a local MCP client read clipboard history while Clipster is running. The server is disabled by default and listens only on `127.0.0.1`, starting with port 38473 and trying successive ports through 38572 if occupied. Copy the actual endpoint and bearer token from the settings pane and configure your client to send `Authorization: Bearer <token>` with its Streamable HTTP requests. The port can change when the server restarts, so update the client if needed. Treat the token like a password: anyone with it can read your clipboard history. Disable the feature to stop access.

The `get_latest_item` tool returns the latest item. `list_items` accepts optional `appName`, `bundleId`, `from` and `to` (ISO 8601 timestamps), `limit` (1–100, default 50), `cursor`, `searchTerms` and `pinnedOnly`; pass `nextCursor` from a response as `cursor` to retrieve the next page. `history_statistics` reports totals by source app and UTC day, optionally filtered by date. Results contain text and file metadata, but not attachment data or archived items. This server supports MCP protocol version 2025-03-26. Clients must support Streamable HTTP and custom authorization headers.

## Your data and privacy

Clipster is 100 % offline and works entirely on-device: no tracking, no telemetry, no analytics, no ads — and it never contacts a server. Clipboard history is stored locally in `~/Library/Application Support/Clipster/`. It is not uploaded by Clipster. This folder contains the SQLite history database, settings and (when configured) file attachments. Copied text and files can contain sensitive information; configure the application blacklist and retention settings to match your needs.

## Development

On macOS 15 or later with Xcode installed, run `swift build` from the repository root to build the app and `swift test` to run the regression tests. The tests use temporary databases and files. GitHub Actions runs them on pull requests and before release builds.

## Help and feedback

Please report issues or request features in the [GitHub issue tracker](https://github.com/anga83/clipster/issues).
