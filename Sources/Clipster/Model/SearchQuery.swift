import Foundation

/// Extracts optional search operators while preserving ordinary search text.
struct SearchQuery {
    struct DateRange {
        let start: Date
        let end: Date
    }

    var text: String
    var app: String?
    var dateRange: DateRange?

    init(_ input: String, now: Date = Date(), calendar: Calendar = .current) {
        let pattern = #"(?i)(?:^|\s)(app|date|datum):("[^"]+"|(?:letzte[nr]?|last|älter\s+als|aelter\s+als|older\s+than)\s+(?:\d+|zwei|drei|vier|two|three|four)\s+(?:tage[n]?|days?|wochen?|weeks?|monate[n]?|months?)\b|[^\s"]+)"#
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
            } else if key != "app", dateRange == nil {
                dateRange = Self.parseDate(value, now: now, calendar: calendar)
                recognized = dateRange != nil
            }
            if recognized, let range = Range(match.range, in: remaining) {
                remaining.replaceSubrange(range, with: "")
            }
        }
        text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDate(_ value: String, now: Date, calendar: Calendar) -> DateRange? {
        let lower = value.lowercased()
        let today = calendar.startOfDay(for: now)
        func day(_ date: Date) -> DateRange { DateRange(start: date, end: date) }
        if ["today", "heute"].contains(lower) { return day(today) }
        if ["yesterday", "gestern"].contains(lower), let date = calendar.date(byAdding: .day, value: -1, to: today) { return day(date) }

        let months = ["januar", "februar", "märz", "april", "mai", "juni", "juli", "august", "september", "oktober", "november", "dezember"]
        let englishMonths = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        if let index = months.firstIndex(of: lower) ?? englishMonths.firstIndex(of: lower),
           let start = calendar.date(from: DateComponents(year: calendar.component(.year, from: now), month: index + 1, day: 1)),
           let next = calendar.date(byAdding: .month, value: 1, to: start),
           let end = calendar.date(byAdding: .day, value: -1, to: next) {
            return DateRange(start: start, end: end)
        }

        let normalized = lower.replacingOccurrences(of: "-", with: " ")
        let parts = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        let prefix: Int
        let older: Bool
        if parts.first == "letzte" || parts.first == "letzten" || parts.first == "letzter" || parts.first == "last" {
            prefix = 1; older = false
        } else if parts.count >= 2 && ((parts[0] == "älter" || parts[0] == "aelter") && parts[1] == "als" || parts[0] == "older" && parts[1] == "than") {
            prefix = 2; older = true
        } else {
            prefix = 0; older = false
        }
        let numberWords = ["zwei": 2, "drei": 3, "vier": 4, "two": 2, "three": 3, "four": 4]
        if prefix > 0, parts.count == prefix + 2,
           let count = Int(parts[prefix]) ?? numberWords[parts[prefix]], (1...10_000).contains(count) {
            let unit = parts[prefix + 1]
            let component: Calendar.Component
            let amount: Int
            switch unit {
            case "tag", "tage", "tagen", "day", "days": component = .day; amount = count
            case "woche", "wochen", "week", "weeks": component = .day; amount = count * 7
            case "monat", "monate", "monaten", "month", "months": component = .month; amount = count
            default: return nil
            }
            guard let cutoff = calendar.date(byAdding: component, value: -amount, to: today) else { return nil }
            if older {
                guard let end = calendar.date(byAdding: .day, value: -1, to: cutoff) else { return nil }
                return DateRange(start: .distantPast, end: end)
            }
            return DateRange(start: cutoff, end: today)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        if let parsed = formatter.date(from: value), formatter.string(from: parsed) == value { return day(parsed) }
        return nil
    }
}

/// A completed filter displayed as a removable search token.
struct SearchFilterToken: Identifiable, Equatable {
    let id = UUID()
    let expression: String
    var kind: String { expression.lowercased().hasPrefix("app:") ? "app" : "date" }
}

extension SearchQuery {
    struct Suggestion: Hashable {
        let label: String
        let expression: String
    }

    /// Returns completions for the unfinished filter at the end of the search text.
    static func suggestions(in input: String, appNames: [String]) -> (Range<String.Index>, [Suggestion])? {
        let regex = try! NSRegularExpression(pattern: #"(?i)(?:^|\s)(app|date|datum):([^\n]*)$"#)
        guard let match = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)),
              let keyRange = Range(match.range(at: 1), in: input),
              let valueRange = Range(match.range(at: 2), in: input) else { return nil }
        let key = input[keyRange].lowercased()
        let value = String(input[valueRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let candidates: [Suggestion]
        if key == "app" {
            let counts = appNames.reduce(into: [String: Int]()) { counts, name in
                if !name.isEmpty { counts[name, default: 0] += 1 }
            }
            candidates = counts.keys.filter { value.isEmpty || $0.localizedCaseInsensitiveContains(value) }
                .sorted { counts[$0] == counts[$1] ? $0.localizedCaseInsensitiveCompare($1) == .orderedAscending : counts[$0, default: 0] > counts[$1, default: 0] }
                .prefix(3).map { name in
                    Suggestion(label: name, expression: "app:\"\(name)\"")
                }
        } else {
            var values = ["today", "yesterday", "last 7 days"]
            let relative = try! NSRegularExpression(pattern: #"(?i)^(last|older than)\s+(\d+|two|three|four)(?:\s+\w*)?$"#)
            if let relativeMatch = relative.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
               let prefix = Range(relativeMatch.range(at: 1), in: value),
               let number = Range(relativeMatch.range(at: 2), in: value) {
                values = ["days", "weeks", "months"].map { "\(value[prefix]) \(value[number]) \($0)" }
            }
            candidates = values.filter { value.isEmpty || $0.localizedCaseInsensitiveContains(value) }
                .map { Suggestion(label: $0, expression: "\(key):\"\($0)\"") }
        }
        return (keyRange.lowerBound..<input.endIndex, candidates)
    }

    /// A filter becomes a token only after a complete value and a trailing space.
    static func completedFilter(in input: String) -> (SearchFilterToken, Range<String.Index>)? {
        let pattern = #"(?i)(?:^|\s)(app|date|datum):("[^"]+"|(?:letzte[nr]?|last|älter\s+als|aelter\s+als|older\s+than)\s+(?:\d+|zwei|drei|vier|two|three|four)\s+(?:tage[n]?|days?|wochen?|weeks?|monate[n]?|months?)|[^\s"]+)\s"#
        let regex = try! NSRegularExpression(pattern: pattern)
        for match in regex.matches(in: input, range: NSRange(input.startIndex..., in: input)) {
            guard let full = Range(match.range, in: input),
                  let key = Range(match.range(at: 1), in: input),
                  let value = Range(match.range(at: 2), in: input) else { continue }
            let expression = String(input[key.lowerBound..<value.upperBound])
            let parsed = SearchQuery(expression)
            if parsed.app != nil || parsed.dateRange != nil {
                return (SearchFilterToken(expression: expression), full)
            }
        }
        return nil
    }

    static func hasPendingFilter(in input: String) -> Bool {
        let regex = try! NSRegularExpression(pattern: #"(?i)(?:^|\s)(?:app|date|datum):"#)
        return regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil
    }
}
