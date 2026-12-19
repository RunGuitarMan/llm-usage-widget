import Foundation

enum UsageFormat {
    private static let posix = Locale(identifier: "en_US_POSIX")

    private static func trimmedFormatter(locale: Locale, digits: Int) -> NumberFormatter {
        let key = "LLMUsage.NF.trimmed|\(locale.identifier)|\(digits)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? NumberFormatter { return cached }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = digits
        dict[key] = formatter
        return formatter
    }

    private static func exactFormatter(locale: Locale) -> NumberFormatter {
        let key = "LLMUsage.NF.exact|\(locale.identifier)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? NumberFormatter { return cached }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        // Grouping follows the selected interface locale.
        formatter.groupingSize = 3
        formatter.maximumFractionDigits = 0
        dict[key] = formatter
        return formatter
    }

    private static func dayKeyFormatter(timezone: String) -> DateFormatter {
        let tz = TimeZone(identifier: timezone) ?? TimeZone(secondsFromGMT: 0)!
        let key = "LLMUsage.DF.dayKey|\(tz.identifier)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let formatter = DateFormatter()
        formatter.locale = posix
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = tz
        formatter.dateFormat = "yyyyMMdd"
        dict[key] = formatter
        return formatter
    }

    private static func dateFormatter(locale: Locale, timezone: String, includeTime: Bool) -> DateFormatter {
        let tz = TimeZone(identifier: timezone)
        let key = "LLMUsage.DF.date|\(locale.identifier)|\(tz?.identifier ?? "current:\(TimeZone.current.identifier)")|\(includeTime ? 1 : 0)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = tz
        formatter.dateStyle = .medium
        formatter.timeStyle = includeTime ? .short : .none
        dict[key] = formatter
        return formatter
    }

    private static func timeFormatter(locale: Locale) -> DateFormatter {
        let key = "LLMUsage.DF.time|\(locale.identifier)|\(TimeZone.current.identifier)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeStyle = .short
        dict[key] = formatter
        return formatter
    }

    static func tokens(_ value: Int64, language: InterfaceLanguage? = nil) -> String {
        let number = Double(value)
        if value >= 999_950 { return trimmed(number / 1_000_000, digits: 2, language: language) + "M" }
        if value >= 1_000 { return trimmed(number / 1_000, digits: 1, language: language) + "K" }
        return String(value)
    }
    private static func trimmed(_ value: Double, digits: Int, language: InterfaceLanguage? = nil) -> String {
        let formatter = trimmedFormatter(locale: language?.locale ?? L10n.locale, digits: digits)
        return formatter.string(from: NSNumber(value: value)) ?? "0"
    }
    static func decimal(_ value: Double) -> String { trimmed(value, digits: 6) }
    static func exact(_ value: Int64, language: InterfaceLanguage? = nil) -> String {
        let formatter = exactFormatter(locale: language?.locale ?? L10n.locale)
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
    static func cost(_ value: Double, language: InterfaceLanguage? = nil) -> String {
        String(format: "$%.2f", locale: (language?.locale ?? L10n.locale), value == 0 ? 0 : value)
    }
    static func cost(_ usage: TokenUsage, language: InterfaceLanguage? = nil) -> String {
        cost(usage.cost, language: language)
    }
    /// At most six characters; the menu keeps the full cents-precision amount.
    static func menuBarCost(_ usage: TokenUsage?) -> String {
        guard let usage else { return "···" }
        guard usage.cost.isFinite, usage.cost >= 0 else { return "—" }
        let prefix = "$"
        if usage.cost < 99.995 { return prefix + String(format: "%.2f", locale: L10n.locale, usage.cost) }
        if usage.cost < 999.95 { return prefix + trimmed(usage.cost, digits: 1) }
        for (unit, divisor): (String, Double) in [("K", 1_000), ("M", 1_000_000), ("B", 1_000_000_000)] {
            if usage.cost < divisor * 999.95 {
                let value = usage.cost / divisor
                return prefix + trimmed(value, digits: value < 99.95 ? 1 : 0) + unit
            }
        }
        return prefix + "1T+"
    }
    static func percent(_ fraction: Double, language: InterfaceLanguage? = nil) -> String {
        if fraction > 0 && fraction < 0.0001 { return "<" + trimmed(0.01, digits: 2, language: language) + "%" }
        return String(format: "%.2f%%", locale: (language?.locale ?? L10n.locale), fraction * 100)
    }
    static func menuBarPercent(count: Int64, total: Int64) -> String {
        guard total > 0, count > 0 else { return "0%" }
        let percent = Double(count) / Double(total) * 100
        return percent < 0.1 ? "<" + trimmed(0.1, digits: 1) + "%" : String(format: "%.1f%%", locale: L10n.locale, percent)
    }
    static func shortID(_ id: String) -> String { String(id.prefix(8)) }
    static func dayKey(_ date: Date, timezone: String = "UTC") -> String {
        dayKeyFormatter(timezone: timezone).string(from: date)
    }
    static func date(_ date: Date, timezone: String = TimeZone.current.identifier, includeTime: Bool = false, language: InterfaceLanguage? = nil) -> String {
        dateFormatter(locale: language?.locale ?? L10n.locale, timezone: timezone, includeTime: includeTime).string(from: date)
    }
    static func time(_ date: Date, language: InterfaceLanguage? = nil) -> String {
        timeFormatter(locale: language?.locale ?? L10n.locale).string(from: date)
    }
    static func activity(_ session: UsageSession, timezone: String) -> String {
        guard let date = session.lastActivity else { return L10n.text("Время не указано") }
        return self.date(date, timezone: timezone, includeTime: session.activityHasTime)
    }
}
