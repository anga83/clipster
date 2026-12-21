import Foundation

/// Extracts optional search operators while preserving ordinary search text.
struct SearchQuery {
    var text: String
    var app: String?
    var date: Date?

    init(_ input: String, now: Date = Date(), calendar: Calendar = .current) {
        let pattern = #"(?i)(?:^|\s)(app|date|datum):("[^"]+"|[^\s"]+)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
        var remaining = input
        for match in matches.reversed() {
            guard let keyRange = Range(match.range(at: 1), in: input),
                  let valueRange = Range(match.range(at: 2), in: input) else { continue }
            let key = input[keyRange].lowercased()
            let value = String(input[valueRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            var recognized = false
            if key == "app", app == nil, !value.isEmpty {
                app = value
                recognized = true
            } else if key != "app", date == nil {
                let lower = value.lowercased()
                if ["today", "heute"].contains(lower) {
                    date = now
                } else if ["yesterday", "gestern"].contains(lower) {
                    date = calendar.date(byAdding: .day, value: -1, to: now)
                } else {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.calendar = calendar
                    formatter.timeZone = calendar.timeZone
                    formatter.dateFormat = "yyyy-MM-dd"
                    formatter.isLenient = false
                    if let parsed = formatter.date(from: value), formatter.string(from: parsed) == value {
                        date = parsed
                    }
                }
                recognized = date != nil
            }
            if recognized, let range = Range(match.range, in: remaining) {
                remaining.replaceSubrange(range, with: "")
            }
        }
        text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
