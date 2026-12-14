# Clipster MCP server

Clipster can expose its clipboard history to a local MCP client over Streamable HTTP. Open **Settings → Optional Features**, enable **MCP Server**, and copy the endpoint and bearer token shown there. Clipster must remain running. The server is disabled by default and listens only on `127.0.0.1`. It tries port 38473 first, then successive ports through 38572 if they are occupied. The port may change after a restart; update the client's endpoint if necessary. If all ports are occupied, settings show an error.

The token grants access to clipboard history, which may contain sensitive information. Keep it private and disable the server when access is not needed. Configure an MCP client for Streamable HTTP using the endpoint above and the header `Authorization: Bearer <TOKEN>`. The server supports MCP protocol version `2025-03-26`.

## Tools

- `get_latest_item`: returns the newest history item; no arguments.
- `list_items`: returns items newest first. Optional arguments: `appName` (exact application name), `bundleId` (exact bundle identifier), `from` and `to` (inclusive ISO 8601 timestamps), `limit` (1–100, default 50), `cursor`, `pinnedOnly` (boolean), and `searchTerms` (array of non-empty strings). Every search term must occur in the text or URL; SQLite LIKE matches ASCII case-insensitively and treats non-ASCII case sensitively. Matching is literal substring matching. To retrieve the next page, pass the previous result's `nextCursor` as `cursor` with the same filters.

- `history_statistics`: returns `total`, `byApp` and `byDayUTC` counts. Optional `from` and `to` are inclusive ISO 8601 timestamps. Missing application names are returned as null. Days are UTC.

Tools are discoverable using `tools/list`. The list description explains how to follow `nextCursor`; clients must actually follow it to retrieve all results. Pagination is not a snapshot: changes while paging can affect results.

Items include text or file metadata, timestamp, source application, window title when available, and pin status. Binary attachment contents and archived items are not returned. Tool results contain JSON in their text content.

## Example request

Replace `<TOKEN>` with the token displayed in settings and use the endpoint shown there (port 38473 is only an example). This requests the newest 10 items:

```sh
curl -sS http://127.0.0.1:38473/mcp \
  -H 'Authorization: Bearer <TOKEN>' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  --data '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_items","arguments":{"limit":10}}}'
```

For example, filter by application and time with arguments such as `{"appName":"Terminal","from":"2026-01-01T00:00:00Z","to":"2026-12-31T23:59:59Z","limit":10}`. MCP clients normally perform initialization and discover the tools automatically. The server also supports the MCP `initialize`, `ping`, `tools/list` and `tools/call` methods.
