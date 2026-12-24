import ArgumentParser
import Foundation

/// Shared `--from / --to / --year` flags. Compose into commands via `@OptionGroup`.
///
/// Accepts `YYYY-MM-DD` or full ISO 8601. A plain date is a day in the local time zone,
/// the same days the statistics count. `--year YYYY` is shorthand for
/// `--from YYYY-01-01 --to YYYY-12-31`.
struct DateFilter: ParsableArguments {
    @Option(name: .long, help: "Only include entries on or after this date (YYYY-MM-DD or ISO 8601).")
    var from: String?

    @Option(name: .long, help: "Only include entries on or before this date.")
    var to: String?

    @Option(name: .long, help: "Shorthand for --from YYYY-01-01 --to YYYY-12-31.")
    var year: Int?

    /// Returns Cocoa-epoch seconds (matching `ZDATE`) for the lower and upper bounds.
    /// nil means unbounded on that side.
    func cocoaRange() throws -> (Double?, Double?) {
        if year != nil && (from != nil || to != nil) {
            throw ValidationError("--year is mutually exclusive with --from / --to.")
        }
        return try Self.cocoaRange(from: from, to: to, year: year)
    }

    static func cocoaRange(from: String?, to: String?, year: Int?) throws -> (Double?, Double?) {
        if let y = year {
            let text = String(format: "%04d", y)
            let lower = try parseDate("\(text)-01-01")
            let upper = try parseDate("\(text)-12-31", endOfDayIfBare: true)
            return (lower, upper)
        }
        let lower = try from.map { try parseDate($0) }
        let upper = try to.map { try parseDate($0, endOfDayIfBare: true) }
        return (lower, upper)
    }

    private static func parseDate(_ s: String, endOfDayIfBare: Bool = false) throws -> Double {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        // Bare YYYY-MM-DD
        if trimmed.count == 10, trimmed.contains("-") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.dateFormat = "yyyy-MM-dd"
            guard let day = f.date(from: trimmed), f.string(from: day) == trimmed else {
                throw ValidationError("Could not parse date '\(s)'. Use YYYY-MM-DD or ISO 8601.")
            }
            let next = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: day) ?? day
            return endOfDayIfBare ? next.timeIntervalSinceReferenceDate - 0.001 : day.timeIntervalSinceReferenceDate
        }
        return try iso8601(trimmed)
    }

    private static func iso8601(_ s: String) throws -> Double {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) {
            return d.timeIntervalSinceReferenceDate
        }
        // Try with fractional seconds
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) {
            return d.timeIntervalSinceReferenceDate
        }
        throw ValidationError("Could not parse date '\(s)'. Use YYYY-MM-DD or ISO 8601.")
    }
}
