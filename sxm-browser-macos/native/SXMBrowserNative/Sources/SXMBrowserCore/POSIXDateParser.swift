import Foundation

/// Thread-safe cache of `DateFormatter` instances for fixed POSIX header timestamps.
///
/// Nanonis `.sxm` and `.dat` headers omit timezone offsets and record instrument
/// wall-clock timestamps, so parsing uses `timeZone` (defaulting to `.current`).
final class POSIXDateParser: @unchecked Sendable {
    private let lock = NSLock()
    private let formatters: [DateFormatter]

    init(formats: [String], timeZone: TimeZone = .current) {
        self.formatters = formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            return formatter
        }
    }

    func date(from raw: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        for formatter in formatters {
            if let parsed = formatter.date(from: raw) {
                return parsed
            }
        }
        return nil
    }
}
