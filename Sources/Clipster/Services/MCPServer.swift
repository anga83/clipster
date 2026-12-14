import Foundation
import Network
import SQLite3
import Combine

/// Local, read-only MCP endpoint. Each connection handles one bounded HTTP request.
final class MCPServer: ObservableObject {
    static let shared = MCPServer()
    private static let firstPort: UInt16 = 38473
    private static let lastPort: UInt16 = 38572
    @Published private(set) var status = "Stopped"
    @Published private(set) var endpoint: String?
    private let databaseURL: URL
    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clipster/clipster.db")
    }
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "clipster.mcp")
    private let tokenKey = "mcpAccessToken"
    var token: String {
        if let value = UserDefaults.standard.string(forKey: tokenKey), !value.isEmpty { return value }
        let value = UUID().uuidString + UUID().uuidString
        UserDefaults.standard.set(value, forKey: tokenKey)
        return value
    }
    func start() {
        guard listener == nil else { return }
        status = "Starting"
        endpoint = nil
        start(port: Self.firstPort, token: token)
    }

    private func start(port: UInt16, token: String) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                DispatchQueue.main.async {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.endpoint = "http://127.0.0.1:\(port)/mcp"
                        self.status = "Running"
                    case .waiting(let error), .failed(let error):
                        if case .posix(.EADDRINUSE) = error, port < Self.lastPort {
                            self.listener = nil
                            listener.cancel()
                            self.start(port: port + 1, token: token)
                        } else {
                            self.endpoint = nil
                            self.status = "Error: \(error.localizedDescription)"
                            self.listener = nil
                            listener.cancel()
                        }
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: self?.queue ?? .global())
                self?.receive(connection, buffer: Data(), token: token, port: port)
            }
            listener.start(queue: queue)
        } catch { status = "Error: \(error.localizedDescription)" }
    }
    func stop() { listener?.cancel(); listener = nil; endpoint = nil; status = "Stopped" }

    private func receive(_ connection: NWConnection, buffer: Data, token: String, port: UInt16) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            guard buffer.count <= 1_048_576, error == nil else { connection.cancel(); return }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { self?.receive(connection, buffer: buffer, token: token, port: port) }; return
            }
            guard let header = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { connection.cancel(); return }
            let lines = header.components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2 { headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            guard headers["transfer-encoding"] == nil, let length = Int(headers["content-length"] ?? "0"), length >= 0, length <= 1_000_000 else { self?.reply(connection, status: 400, body: nil); return }
            let body = buffer[end.upperBound...]
            if body.count < length { if complete { connection.cancel() } else { self?.receive(connection, buffer: buffer, token: token, port: port) }; return }
            guard lines.first == "POST /mcp HTTP/1.1" else { self?.reply(connection, status: 405, body: nil); return }
            guard headers["host"] == "127.0.0.1:\(port)", headers["origin"] == nil else { self?.reply(connection, status: 403, body: nil); return }
            guard headers["authorization"] == "Bearer \(token)" else { self?.reply(connection, status: 401, body: nil); return }
            self?.handle(connection, data: Data(body.prefix(length)))
        }
    }
    private func reply(_ connection: NWConnection, status: Int, body: [String: Any]?) {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
        let header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 202 ? "Accepted" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
    }
    private func handle(_ connection: NWConnection, data: Data) {
        guard let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else { reply(connection, status: 400, body: nil); return }
        guard let id = request["id"] else { reply(connection, status: 202, body: nil); return }
        let params = request["params"] as? [String: Any] ?? [:]
        var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            response["result"] = ["protocolVersion": "2025-03-26", "capabilities": ["tools": [:]], "serverInfo": ["name": "clipster", "version": "1.0"]]
        case "ping": response["result"] = [:]
        case "tools/list":
            let properties: [String: Any] = ["appName": ["type": "string"], "bundleId": ["type": "string"], "from": ["type": "string", "description": "ISO 8601 inclusive"], "to": ["type": "string", "description": "ISO 8601 inclusive"], "limit": ["type": "integer", "minimum": 1, "maximum": 100], "cursor": ["type": "string", "description": "Pass nextCursor from the previous result with the same filters; repeat until nextCursor is absent"], "searchTerms": ["type": "array", "items": ["type": "string"], "description": "All terms must occur in the text or URL; case-insensitive for ASCII"], "pinnedOnly": ["type": "boolean", "description": "Return pinned items only"]]
            response["result"] = ["tools": [["name": "get_latest_item", "description": "Get the latest clipboard item", "inputSchema": ["type": "object", "properties": [:]]], ["name": "list_items", "description": "List clipboard items newest first. Results contain items and optionally nextCursor; pass nextCursor as cursor with the same filters to fetch the next page, repeating until absent.", "inputSchema": ["type": "object", "properties": properties]], ["name": "history_statistics", "description": "Count clips by source application and UTC day, optionally filtered by inclusive ISO 8601 from and to dates.", "inputSchema": ["type": "object", "properties": ["from": properties["from"]!, "to": properties["to"]!]]]]]
        case "tools/call":
            do {
                guard let name = params["name"] as? String, name == "get_latest_item" || name == "list_items" || name == "history_statistics" else { throw MCPError.invalid("Unknown tool") }
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let result = name == "history_statistics" ? try statistics(arguments) : try query(arguments, latest: name == "get_latest_item")
                let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                response["result"] = ["content": [["type": "text", "text": String(decoding: json, as: UTF8.self)]]]
            } catch { response["result"] = ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]] }
        default: response["error"] = ["code": -32601, "message": "Method not found"]
        }
        reply(connection, status: 200, body: response)
    }
    private enum MCPError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
    }
    private func query(_ args: [String: Any], latest: Bool) throws -> [String: Any] {
        let allowed = Set(["appName", "bundleId", "from", "to", "limit", "cursor", "searchTerms", "pinnedOnly"])
        guard Set(args.keys).isSubset(of: allowed) else { throw MCPError.invalid("Unknown parameter") }
        let limit = latest ? 1 : (args["limit"] as? Int ?? 50)
        guard (1...100).contains(limit), args["limit"] == nil || args["limit"] is Int else { throw MCPError.invalid("limit must be 1–100") }
        let dbPath = databaseURL.path
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { sqlite3_close(db); throw MCPError.invalid("Database unavailable") }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        var conditions: [String] = []; var values: [String] = []
        for (key, column) in [("appName", "source_app_name"), ("bundleId", "source_app_bundle_id")] {
            if let v = args[key] { guard let s = v as? String else { throw MCPError.invalid("Invalid \(key)") }; conditions.append("\(column) = ?"); values.append(s) }
        }
        if let value = args["pinnedOnly"] {
            guard let pinned = value as? Bool else { throw MCPError.invalid("Invalid pinnedOnly") }
            if pinned { conditions.append("is_pinned = 1") }
        }
        if let value = args["searchTerms"] {
            guard let terms = value as? [String], !terms.isEmpty, terms.allSatisfy({ !$0.isEmpty }) else { throw MCPError.invalid("searchTerms must be a non-empty array of non-empty strings") }
            for term in terms {
                let escaped = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
                conditions.append("(content_text LIKE ? ESCAPE '\\' OR content_url LIKE ? ESCAPE '\\')")
                values += ["%\(escaped)%", "%\(escaped)%"]
            }
        }
        let formatter = ISO8601DateFormatter()
        for (key, op) in [("from", ">="), ("to", "<=")] {
            if let v = args[key] { guard let s = v as? String, let d = formatter.date(from: s) else { throw MCPError.invalid("Invalid ISO 8601 \(key)") }; conditions.append("timestamp \(op) ?"); values.append(String(d.timeIntervalSince1970)) }
        }
        if let v = args["cursor"] {
            guard let s = v as? String, let data = Data(base64Encoded: s), let cursor = try? JSONSerialization.jsonObject(with: data) as? [String: String], let t = cursor["timestamp"], Double(t) != nil, let id = cursor["id"] else { throw MCPError.invalid("Invalid cursor") }
            conditions.append("(timestamp < ? OR (timestamp = ? AND id < ?))"); values += [t, t, id]
        }
        let whereSQL = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let sql = "SELECT id, content_type, content_text, content_url, timestamp, source_app_bundle_id, source_app_name, source_window_title, is_pinned, attachment_filename, attachment_file_extension, attachment_uti FROM clipboard_history\(whereSQL) ORDER BY timestamp DESC, id DESC LIMIT \(limit + 1)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw MCPError.invalid("Database query failed") }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() { sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) }
        var items: [[String: Any]] = []; var last: (String, Double)?; var hasMore = false
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw MCPError.invalid("Database read failed") }
            if items.count == limit { hasMore = true; break }
            func text(_ i: Int32) -> String? { sqlite3_column_text(statement, i).map { String(cString: $0) } }
            guard let id = text(0) else { continue }
            let time = sqlite3_column_double(statement, 4); last = (id, time)
            var item: [String: Any] = ["id": id, "type": sqlite3_column_int(statement, 1) == 0 ? "text" : "file", "timestamp": formatter.string(from: Date(timeIntervalSince1970: time)), "isPinned": sqlite3_column_int(statement, 8) != 0]
            for (key, index) in [("text", 2), ("fileURL", 3), ("bundleId", 5), ("appName", 6), ("windowTitle", 7), ("filename", 9), ("fileExtension", 10), ("uti", 11)] { if let value = text(Int32(index)) { item[key] = value } }
            items.append(item)
        }
        var result: [String: Any] = ["items": items]
        if hasMore, let last, let data = try? JSONSerialization.data(withJSONObject: ["id": last.0, "timestamp": String(last.1)]) { result["nextCursor"] = data.base64EncodedString() }
        return result
    }
    private func statistics(_ args: [String: Any]) throws -> [String: Any] {
        guard Set(args.keys).isSubset(of: ["from", "to"]) else { throw MCPError.invalid("Unknown parameter") }
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { sqlite3_close(db); throw MCPError.invalid("Database unavailable") }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        let formatter = ISO8601DateFormatter()
        var clauses: [String] = []; var dates: [Double] = []
        for (key, op) in [("from", ">="), ("to", "<=")] {
            if let value = args[key] {
                guard let string = value as? String, let date = formatter.date(from: string) else { throw MCPError.invalid("Invalid ISO 8601 \(key)") }
                clauses.append("timestamp \(op) ?"); dates.append(date.timeIntervalSince1970)
            }
        }
        let filter = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        func grouped(_ expression: String) throws -> [[String: Any]] {
            var statement: OpaquePointer?
            let sql = "SELECT \(expression), COUNT(*) FROM clipboard_history\(filter) GROUP BY 1 ORDER BY 2 DESC, 1 ASC"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw MCPError.invalid("Database query failed") }
            defer { sqlite3_finalize(statement) }
            for (index, date) in dates.enumerated() { sqlite3_bind_double(statement, Int32(index + 1), date) }
            var rows: [[String: Any]] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw MCPError.invalid("Database read failed") }
                let value: Any = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? NSNull() as Any
                rows.append(["value": value, "count": sqlite3_column_int64(statement, 1)])
            }
            return rows
        }
        let apps = try grouped("source_app_name")
        let days = try grouped("date(timestamp, 'unixepoch')")
        return ["total": apps.reduce(Int64(0)) { $0 + ($1["count"] as? Int64 ?? 0) }, "byApp": apps, "byDayUTC": days]
    }

}
