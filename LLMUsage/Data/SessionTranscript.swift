import Foundation
import CoreFoundation

enum TranscriptKind: String, Sendable { case user, assistant, thinking, tool, context }

enum TranscriptEffort {
    enum Tier: Int, Comparable, Sendable {
        case low = 0
        case medium = 1
        case high = 2
        case max = 3

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch cleaned {
        case "minimal", "min": return "minimal"
        case "extra-low", "extralow", "xlow": return "extra-low"
        case "low": return "low"
        case "medium", "med": return "medium"
        case "high": return "high"
        case "xhigh", "extra-high", "extrahigh": return "xhigh"
        case "max", "maximum": return "max"
        case "ultra": return "ultra"
        default: return nil
        }
    }

    static func fromModel(_ model: String?) -> String? {
        guard let model else { return nil }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") {
            let inside = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
            if let normalized = normalize(inside) { return normalized }
        }
        let lower = trimmed.lowercased()
        for (suffix, effort) in [
            ("-extra-low", "extra-low"),
            ("-extra-high", "xhigh"),
            ("-xhigh", "xhigh"),
            ("-minimal", "minimal"),
            ("-medium", "medium"),
            ("-high", "high"),
            ("-low", "low")
        ] {
            if lower.hasSuffix(suffix), lower.count > suffix.count {
                return effort
            }
        }
        return nil
    }

    static func extract(from message: [String: Any], outer: [String: Any] = [:], model: String? = nil) -> String? {
        let candidates: [Any?] = [
            outer["perTurnEffort"],
            outer["effort"],
            outer["reasoning_effort"],
            outer["reasoningEffort"],
            TranscriptJSON.object(message["output_config"])["effort"],
            TranscriptJSON.object(outer["output_config"])["effort"],
            message["perTurnEffort"],
            message["effort"],
            message["reasoning_effort"],
            message["reasoningEffort"],
            TranscriptJSON.object(message["reasoning"])["effort"],
            TranscriptJSON.object(outer["reasoning"])["effort"]
        ]
        for candidate in candidates {
            if let normalized = normalize(candidate as? String) { return normalized }
        }
        return fromModel(model)
    }

    static func tier(for effort: String) -> Tier {
        switch normalize(effort) ?? effort.lowercased() {
        case "minimal", "extra-low", "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh", "max", "ultra": return .max
        default: return .medium
        }
    }
}

struct TranscriptThinking: Equatable, Sendable {
    enum TokenSource: String, Equatable, Sendable {
        case recorded
        case estimated
    }

    var text: String
    var isEncrypted: Bool
    var tokens: Int64?
    var tokenSource: TokenSource?
    var outputTokens: Int64?
    var durationSeconds: Double?

    init(
        text: String = "",
        isEncrypted: Bool = false,
        tokens: Int64? = nil,
        tokenSource: TokenSource? = nil,
        outputTokens: Int64? = nil,
        durationSeconds: Double? = nil
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = cleaned
        self.isEncrypted = isEncrypted
        let validTokens = tokens.flatMap { $0 >= 0 ? $0 : nil }
        if let validTokens, validTokens > 0 || cleaned.isEmpty {
            self.tokens = validTokens
            self.tokenSource = tokenSource ?? .recorded
        } else if !cleaned.isEmpty {
            self.tokens = Self.estimateTokens(in: cleaned)
            self.tokenSource = .estimated
        } else {
            self.tokens = nil
            self.tokenSource = nil
        }
        if let outputTokens, outputTokens > 0 {
            self.outputTokens = max(outputTokens, self.tokens ?? 0)
        } else {
            self.outputTokens = nil
        }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0, durationSeconds <= 1_000_000_000 {
            self.durationSeconds = durationSeconds
        } else {
            self.durationSeconds = nil
        }
    }

    static func estimateTokens(in text: String) -> Int64 {
        let bytes = text.utf8.count
        guard bytes > 0 else { return 0 }
        return max(1, Int64((bytes + 3) / 4))
    }

    var isMeaningful: Bool {
        !text.isEmpty || (tokens ?? 0) > 0 || durationSeconds != nil
    }

    var shareOfOutput: Double? {
        guard let tokens, tokens > 0, let outputTokens, outputTokens > 0 else { return nil }
        let total = max(outputTokens, tokens)
        return Double(tokens) / Double(total)
    }

    var tokensPerSecond: Double? {
        guard let tokens, tokens > 0, let durationSeconds, durationSeconds > 0 else { return nil }
        let rate = Double(tokens) / durationSeconds
        return rate.isFinite && (rate * 60).isFinite ? rate : nil
    }

    mutating func applyRecordedUsage(reasoningTokens: Int64?, outputTokens: Int64?) {
        if let reasoningTokens, reasoningTokens > 0 {
            self.tokens = reasoningTokens
            self.tokenSource = .recorded
        }
        if let outputTokens, outputTokens > 0 {
            self.outputTokens = max(outputTokens, self.tokens ?? 0)
        }
    }

    func merged(with other: TranscriptThinking) -> TranscriptThinking {
        let combinedText: String
        if text.isEmpty { combinedText = other.text }
        else if other.text.isEmpty || text == other.text { combinedText = text }
        else { combinedText = text + "\n\n" + other.text }

        let recorded: Int64?
        switch (tokenSource == .recorded ? tokens : nil, other.tokenSource == .recorded ? other.tokens : nil) {
        case let (a?, b?): recorded = max(a, b)
        case let (a?, nil): recorded = a
        case let (nil, b?): recorded = b
        case (nil, nil): recorded = nil
        }

        let combinedOutput: Int64?
        switch (outputTokens, other.outputTokens) {
        case let (a?, b?): combinedOutput = max(a, b)
        case let (a?, nil): combinedOutput = a
        case let (nil, b?): combinedOutput = b
        case (nil, nil): combinedOutput = nil
        }

        let combinedDuration: Double?
        switch (durationSeconds, other.durationSeconds) {
        case let (a?, b?): combinedDuration = max(a, b)
        case let (a?, nil): combinedDuration = a
        case let (nil, b?): combinedDuration = b
        case (nil, nil): combinedDuration = nil
        }

        return TranscriptThinking(
            text: combinedText,
            isEncrypted: isEncrypted || other.isEncrypted,
            tokens: recorded,
            tokenSource: recorded != nil ? .recorded : nil,
            outputTokens: combinedOutput,
            durationSeconds: combinedDuration
        )
    }

    var exportText: String {
        var header: String
        if let tokens, tokens > 0 {
            header = tokenSource == .estimated
                ? L10n.text("Размышление: ≈ \(tokens) токенов")
                : L10n.text("Размышление: \(tokens) токенов")
        } else {
            header = L10n.text("Размышление")
        }
        if let durationSeconds {
            header += " · " + TranscriptTimingFormat.duration(durationSeconds)
        }
        if !text.isEmpty {
            return header + "\n" + text
        }
        if isEncrypted {
            return header + "\n" + L10n.text("Текст скрыт моделью · записаны метрики")
        }
        return header
    }
}

/// Bound both characters and paragraphs in the timeline. Full text remains in
/// the transcript and opens in the native, virtualized reader.
struct TranscriptTextPreview {
    let text: String
    let isTruncated: Bool

    init(_ source: String) {
        var end = source.startIndex
        var characters = 0
        var lines = 1
        while end < source.endIndex, characters < 600 {
            if source[end].isNewline {
                if lines == 12 { break }
                lines += 1
            }
            characters += 1
            end = source.index(after: end)
        }
        text = String(source[..<end])
        isTruncated = end < source.endIndex
    }
}

final class TranscriptParsedJSON: @unchecked Sendable {
    let object: [String: Any]
    private let lock = NSLock()
    private var cachedText: String?
    private let prettyPrinted: Bool

    init(_ object: [String: Any], prettyPrinted: Bool) {
        self.object = object
        self.prettyPrinted = prettyPrinted
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        if let cachedText { return cachedText }
        let rendered: String
        if prettyPrinted {
            rendered = TranscriptJSON.render(object)
        } else if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            rendered = String(decoding: data, as: UTF8.self)
        } else {
            rendered = TranscriptJSON.render(object)
        }
        cachedText = rendered
        return rendered
    }
}

/// Events share immutable source records. A parallel tool response must not be
/// copied into a new, concatenated string for every tool in that response.
struct TranscriptRecord: Identifiable, Sendable {
    let id = UUID()
    private let rawText: String?
    private let parsed: TranscriptParsedJSON?
    var sequence = 0
    var origin: String? = nil

    var text: String { rawText ?? parsed?.text ?? "" }

    var parsedObject: [String: Any] {
        if let parsed { return parsed.object }
        guard let rawText, !rawText.isEmpty,
              let value = (try? JSONSerialization.jsonObject(with: Data(rawText.utf8))) as? [String: Any] else {
            return [:]
        }
        return value
    }

    init(text: String, sequence: Int = 0, origin: String? = nil) {
        self.rawText = text
        self.parsed = nil
        self.sequence = sequence
        self.origin = origin
    }

    init(object: [String: Any], prettyPrinted: Bool = true, sequence: Int = 0, origin: String? = nil) {
        self.rawText = nil
        self.parsed = TranscriptParsedJSON(object, prettyPrinted: prettyPrinted)
        self.sequence = sequence
        self.origin = origin
    }
}

struct TranscriptEvent: Identifiable, Sendable {
    var id: String
    var kind: TranscriptKind
    var title: String
    var text: String = ""
    var input: String = ""
    var output: String = ""
    var timestamp: Date?
    var model: String?
    var effort: String?
    var thinking: TranscriptThinking?
    var callID: String?
    var isError = false
    var hasResult = false
    var records: [TranscriptRecord] = []
    var requestIDs: [String] = []
    var isUsageOnly = false
    var isToolResultOnly = false
    var timing: TranscriptTiming?
    var service: TranscriptServiceEvent?
    var toolIssue: TranscriptToolIssue?
    var isHiddenContext: Bool { kind == .context && service == nil }
    var origin: String? { records.compactMap(\.origin).first.map { ($0 as NSString).lastPathComponent } }
    var raw: String { records.map(\.text).joined(separator: "\n\n") }

    init(id: String, kind: TranscriptKind, title: String, text: String = "", input: String = "",
         output: String = "", timestamp: Date? = nil, model: String? = nil, effort: String? = nil,
         thinking: TranscriptThinking? = nil, toolIssue: TranscriptToolIssue? = nil, callID: String? = nil,
         isError: Bool = false, hasResult: Bool = false, raw: String = "") {
        self.id = id; self.kind = kind; self.title = title; self.text = text
        self.input = input; self.output = output; self.timestamp = timestamp
        self.model = model; self.effort = effort; self.thinking = thinking; self.toolIssue = toolIssue
        self.callID = callID; self.isError = isError; self.hasResult = hasResult
        if !raw.isEmpty { records = [TranscriptRecord(text: raw)] }
    }

    mutating func attach(_ record: TranscriptRecord?) {
        guard let record, !records.contains(where: { $0.id == record.id }) else { return }
        records.append(record)
    }

    var toolSummary: String? {
        guard kind == .tool, let data = input.data(using: .utf8),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for key in ["title", "description", "command", "cmd", "file_path", "path", "url"] {
            if let value = fields[key] as? String, !value.isEmpty {
                let summary = ["file_path", "path"].contains(key) ? (value as NSString).lastPathComponent : value
                if title.contains(summary) { return nil }
                return String(summary.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            }
        }
        return nil
    }

    var searchableText: String {
        ([title, text, input, output, model ?? "", effort ?? "", thinking?.text ?? "", toolIssue?.searchableText ?? "", raw] + (service?.facts ?? []))
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
    func matches(_ query: String) -> Bool {
        ([title, text, input, output, model ?? "", effort ?? "", thinking?.text ?? "", toolIssue?.searchableText ?? ""] + (service?.facts ?? []))
            .contains { $0.localizedCaseInsensitiveContains(query) }
            || records.contains { $0.text.localizedCaseInsensitiveContains(query) }
    }
    var isMessage: Bool { kind == .user || kind == .assistant }
}

struct SessionTranscript: Sendable {
    var id = UUID()
    var events: [TranscriptEvent]
    var files: [URL] = []
    var relatedFiles: [URL] = []
    var notices: [String] = []
    var requests: [TranscriptRequest] = []
    var usageSupported = false
    var usageUncertain = false
    var usageUncertaintyDates: [Date] = []
    var usageHasUnscopedUncertainty = false
    var imported = false
    var telemetryPricingSpeed: String?
    var claudeSnapshotValidated = false
    var claudeSessionID: String?
    var claudeAccountingCoverage: [ClaudeAccountingCoverage] = []
    var telemetryRates: [String: [String: Double]] = [:]

    mutating func markUsageUncertain(at date: Date?) {
        if usageUncertain && usageUncertaintyDates.isEmpty { usageHasUnscopedUncertainty = true }
        usageUncertain = true
        if let date { usageUncertaintyDates.append(date) }
        else { usageHasUnscopedUncertainty = true }
    }

    func usageIsUncertain(on day: UsageDay) -> Bool {
        usageUncertain && (usageHasUnscopedUncertainty || usageUncertaintyDates.isEmpty
            || usageUncertaintyDates.contains { $0 >= day.date && $0 < day.end })
    }

    /// Placeholder counters that neither a session total nor telemetry resolved.
    /// Checked after recovery, so a later completion clears the warning.
    func hasUnknownCounters(on day: UsageDay?) -> Bool {
        unknownCounterCount(on: day) > 0
    }

    func unknownCounterCount(on day: UsageDay?) -> Int {
        requests.filter { request in
            request.countersUnknown && !request.isReplay && !request.snapshotCovered
                && (day == nil || request.timestamp.map { $0 >= day!.date && $0 < day!.end } ?? true)
        }.count
    }

    var messageCount: Int { events.filter { $0.isMessage && !$0.isUsageOnly }.count }
    var toolCount: Int { events.filter { $0.kind == .tool }.count }
    var exportText: String {
        var exportedRecords = Set<UUID>()
        return events.map { event in
            var parts = ["## \(event.title)"]
            if let date = event.timestamp { parts.append(date.ISO8601Format()) }
            if let model = event.model, !model.isEmpty {
                parts.append(event.effort.map { "\(model) · effort: \($0)" } ?? model)
            } else if let effort = event.effort, !effort.isEmpty {
                parts.append("effort: \(effort)")
            }
            if let thinking = event.thinking { parts.append(thinking.exportText) }
            if let issue = event.toolIssue { parts.append("\(issue.kind.title): \(issue.reason)") }
            if let timing = event.timing { parts.append(timing.exportText) }
            if let service = event.service, !service.facts.isEmpty { parts.append(service.facts.joined(separator: " · ")) }
            if !event.text.isEmpty { parts.append(event.text) }
            if !event.input.isEmpty { parts.append(L10n.text("Передано:\n\(event.input)")) }
            if !event.output.isEmpty { parts.append(L10n.text("Получено:\n\(event.output)")) }
            // Export is lossless, including metadata and unrecognized content blocks.
            for record in event.records where exportedRecords.insert(record.id).inserted {
                parts.append(L10n.text("Исходная запись:\n\(record.text)"))
            }
            return parts.joined(separator: "\n\n")
        }.joined(separator: "\n\n---\n\n")
    }
}

enum FastISO8601 {
    private static let fractionalKey = "LLMUsage.ISO8601.fractional"
    private static let plainKey = "LLMUsage.ISO8601.plain"

    /// Zero-allocation ASCII parser for standard RFC 3339 / ISO-8601 timestamps,
    /// with thread-local Foundation fallback for non-standard calendar forms.
    static func parse(_ text: String) -> Date? {
        if let fast = parseASCII(text) { return fast }
        return fallback(text)
    }

    private static func fallback(_ text: String) -> Date? {
        let dict = Thread.current.threadDictionary
        let fractional: ISO8601DateFormatter
        if let existing = dict[fractionalKey] as? ISO8601DateFormatter {
            fractional = existing
        } else {
            let created = ISO8601DateFormatter()
            created.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            dict[fractionalKey] = created
            fractional = created
        }
        if let date = fractional.date(from: text) { return date }
        let plain: ISO8601DateFormatter
        if let existing = dict[plainKey] as? ISO8601DateFormatter {
            plain = existing
        } else {
            let created = ISO8601DateFormatter()
            dict[plainKey] = created
            plain = created
        }
        return plain.date(from: text)
    }

    private static func parseASCII(_ text: String) -> Date? {
        let utf8 = text.utf8
        return utf8.withContiguousStorageIfAvailable { buf -> Date? in
            parseBytes(buf)
        } ?? parseBytes(Array(text.utf8))
    }

    private static func parseBytes<C: RandomAccessCollection>(_ bytes: C) -> Date? where C.Element == UInt8, C.Index == Int {
        let count = bytes.count
        // Minimum: YYYY-MM-DDTHH:MM:SSZ (20 bytes)
        guard count >= 20 else { return nil }
        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            return (48...57).contains(b) ? Int(b - 48) : nil
        }
        func two(_ index: Int) -> Int? {
            guard let a = digit(index), let b = digit(index + 1) else { return nil }
            return a * 10 + b
        }
        func four(_ index: Int) -> Int? {
            guard let hi = two(index), let lo = two(index + 2) else { return nil }
            return hi * 100 + lo
        }
        guard bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58,
              let year = four(0), year >= 1,
              let month = two(5), (1...12).contains(month),
              let day = two(8),
              let hour = two(11), (0...23).contains(hour),
              let minute = two(14), (0...59).contains(minute),
              let second = two(17), (0...59).contains(second) else { return nil }

        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard day >= 1, day <= maxDay else { return nil }

        var idx = 19
        var fracNum: UInt64 = 0
        var fracDenom: Double = 1.0
        if idx < count && (bytes[idx] == 46 || bytes[idx] == 44) {
            idx += 1
            let fracStart = idx
            while idx < count, let d = digit(idx) {
                if idx - fracStart < 9 {
                    fracNum = fracNum * 10 + UInt64(d)
                    fracDenom *= 10.0
                }
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }
        let fractionSeconds = fracNum > 0 ? Double(fracNum) / fracDenom : 0.0

        guard idx < count else { return nil }
        var offsetSeconds = 0
        let tzByte = bytes[idx]
        if tzByte == 90 || tzByte == 122 {
            idx += 1
            guard idx == count else { return nil }
        } else if tzByte == 43 || tzByte == 45 {
            let sign = tzByte == 43 ? 1 : -1
            idx += 1
            guard idx + 2 <= count, let tzHour = two(idx), (0...23).contains(tzHour) else { return nil }
            idx += 2
            var tzMin = 0
            if idx < count {
                if bytes[idx] == 58 { idx += 1 }
                guard idx + 2 == count, let m = two(idx), (0...59).contains(m) else { return nil }
                tzMin = m
                idx += 2
            }
            guard idx == count else { return nil }
            offsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }

        // Proleptic Gregorian days since 1970-01-01 (Howard Hinnant's algorithm).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468

        let wholeSeconds = days * 86400 + hour * 3600 + minute * 60 + second - offsetSeconds
        return Date(timeIntervalSince1970: Double(wholeSeconds) + fractionSeconds)
    }

    /// Quantizes `date` to integer microseconds and formats `YYYY-MM-DDTHH:MM:SS.ffffffZ`
    /// without Foundation formatter allocations.
    static func formatMicrosUTC(_ date: Date) -> String {
        let micros = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        let fraction = Int((micros % 1_000_000 + 1_000_000) % 1_000_000)
        let totalSeconds = (micros - Int64(fraction)) / 1_000_000
        let secOfDay = Int(((totalSeconds % 86_400) + 86_400) % 86_400)
        let days = (totalSeconds - Int64(secOfDay)) / 86_400
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        var year = Int(yoe + era * 400)
        let doy = Int(doe - (365 * yoe + yoe / 4 - yoe / 100))
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        if month <= 2 { year += 1 }
        guard (1...9999).contains(year) else {
            let whole = Date(timeIntervalSince1970: Double(totalSeconds)).ISO8601Format()
            return String(whole.dropLast()) + String(format: ".%06dZ", fraction)
        }
        let hour = secOfDay / 3_600
        let minute = (secOfDay % 3_600) / 60
        let second = secOfDay % 60
        var buf = [UInt8](repeating: 0, count: 27)
        buf[0] = UInt8(48 + (year / 1_000) % 10)
        buf[1] = UInt8(48 + (year / 100) % 10)
        buf[2] = UInt8(48 + (year / 10) % 10)
        buf[3] = UInt8(48 + year % 10)
        buf[4] = 45
        buf[5] = UInt8(48 + month / 10)
        buf[6] = UInt8(48 + month % 10)
        buf[7] = 45
        buf[8] = UInt8(48 + day / 10)
        buf[9] = UInt8(48 + day % 10)
        buf[10] = 84
        buf[11] = UInt8(48 + hour / 10)
        buf[12] = UInt8(48 + hour % 10)
        buf[13] = 58
        buf[14] = UInt8(48 + minute / 10)
        buf[15] = UInt8(48 + minute % 10)
        buf[16] = 58
        buf[17] = UInt8(48 + second / 10)
        buf[18] = UInt8(48 + second % 10)
        buf[19] = 46
        var f = fraction
        for idx in stride(from: 25, through: 20, by: -1) {
            buf[idx] = UInt8(48 + f % 10)
            f /= 10
        }
        buf[26] = 90
        return String(decoding: buf, as: UTF8.self)
    }
}

enum TranscriptJSON {
    static func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
    static func string(_ value: Any?) -> String? { value as? String }
    static func render(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let text = value as? String { return text }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return String(describing: value) }
        return text
    }
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let n = number.doubleValue
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), n.isFinite, n >= 0, n <= 253_402_300_799_000 else { return nil }
            return Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n)
        }
        guard let text = value as? String else { return nil }
        return FastISO8601.parse(text)
    }
    static func content(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let values = value as? [Any] { return values.map(content).filter { !$0.isEmpty }.joined(separator: "\n\n") }
        let block = object(value)
        if let text = string(block["text"]) { return text }
        if let text = string(block["content"]) { return text }
        if let nested = block["content"] { return content(nested) }
        return render(value)
    }
}

/// Adapts transcript envelopes without discarding their original records. ccusage's
/// aggregated reports are deliberately not treated as a conversation.
struct TranscriptDecoder {
    private(set) var events: [TranscriptEvent] = []
    private struct ToolKey: Hashable { var origin: String?; var id: String }
    private struct CodexContext { var model: String?; var effort: String? }
    private var pendingTools: [ToolKey: Int] = [:]
    private var ambiguousTools: Set<ToolKey> = []
    private var antigravityPendingTools: [String] = []
    private var codexFallbacks: [(String, TranscriptEvent)] = []
    private var codexMessages: [String: [Int]] = [:]
    private var codexReasoningFallbacks: [(String, TranscriptEvent)] = []
    private var codexReasonings: [String: [Int]] = [:]
    private var codexActive = CodexContext()
    private var codexTurns: [String: CodexContext] = [:]
    private var codexActiveTurnID: String?
    private var claudeThinkingByResponse: [String: Int] = [:]
    private var serial = 0
    private var recordSequence = 0
    var source: String
    var origin: String?

    init(source: String) { self.source = source }

    mutating func append(_ record: [String: Any]) {
        recordSequence += 1
        let raw = TranscriptRecord(object: record, prettyPrinted: true, sequence: recordSequence, origin: origin)
        let type = record["type"] as? String ?? ""
        let timestamp = TranscriptJSON.date(record["timestamp"] ?? record["created_at"] ?? record["time_created"] ?? record["time"])
        if source == "claude", let decoded = TranscriptServiceEvent.decode(record) {
            var event = make(.context, text: decoded.text, raw: raw, timestamp: timestamp)
            event.service = decoded.service
            event.title = decoded.service.title
            event.isError = decoded.isError
            events.append(event)
            return
        }
        if source == "nessy" {
            if let decoded = TranscriptServiceEvent.decodeNessy(record) {
                var event = make(.context, text: decoded.text, raw: raw, timestamp: timestamp)
                event.service = decoded.service
                event.title = decoded.service.title
                event.isError = decoded.isError
                events.append(event)
                return
            }
            if type == "system" {
                addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                return
            }
            if type == "tool_result" {
                let message = TranscriptJSON.object(record["message"])
                let parts = message["parts"] as? [[String: Any]] ?? []
                if parts.isEmpty {
                    addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                } else {
                    for part in parts {
                        let response = TranscriptJSON.object(part["functionResponse"])
                        let responseBody = response["response"] ?? part["content"]
                        let bodyObj = TranscriptJSON.object(responseBody)
                        let failed = part["is_error"] as? Bool == true
                            || response["isError"] as? Bool == true
                            || (bodyObj["error"] as? String)?.isEmpty == false
                        result(
                            callID: response["id"] as? String ?? part["tool_use_id"] as? String,
                            value: bodyObj["output"] ?? bodyObj["error"] ?? responseBody,
                            failed: failed,
                            raw: raw,
                            timestamp: timestamp
                        )
                    }
                }
                return
            }
        }
        if record["role"] != nil { decodeMessage(record, outer: record, raw: raw, timestamp: timestamp); return }
        if source == "codex" {
            let payload = TranscriptJSON.object(record["payload"])
            let eventType = type == "event_msg" ? payload["type"] as? String : nil
            updateCodexContext(type: type, eventType: eventType, payload: payload)
            let ctx = codexContext(for: payload)
            if type == "response_item" {
                if payload["type"] as? String == "reasoning" {
                    let summary = Self.codexReasoningText(payload)
                    let encrypted = (payload["encrypted_content"] as? String)?.isEmpty == false
                    if !summary.isEmpty {
                        var event = make(.thinking, raw: raw, timestamp: timestamp)
                        event.model = ctx.model
                        event.effort = ctx.effort
                        event.thinking = TranscriptThinking(text: summary, isEncrypted: encrypted)
                        codexReasonings[summary, default: []].append(events.count)
                        events.append(event)
                    } else {
                        addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                    }
                    return
                }
                decodeMessage(payload, outer: record, raw: raw, timestamp: timestamp,
                              defaultModel: ctx.model, defaultEffort: ctx.effort)
                return
            }
            if type == "event_msg", eventType == "agent_reasoning" {
                let text = (payload["text"] as? String ?? TranscriptJSON.content(payload["message"]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    var event = make(.thinking, raw: raw, timestamp: timestamp)
                    event.model = ctx.model
                    event.effort = ctx.effort
                    event.thinking = TranscriptThinking(text: text)
                    codexReasoningFallbacks.append((text, event))
                } else {
                    addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                }
                return
            }
            if type == "event_msg", let eventType, ["user_message", "agent_message"].contains(eventType) {
                let kind: TranscriptKind = eventType == "user_message" ? .user : .assistant
                let text = TranscriptJSON.content(payload["message"])
                var fallback = make(kind, text: text, raw: raw, timestamp: timestamp)
                if kind == .assistant {
                    fallback.model = ctx.model
                    fallback.effort = ctx.effort
                }
                codexFallbacks.append((kind.rawValue + text, fallback))
                return
            }
            // The readable instructions are useful for debugging, but stay folded.
            addContext(type == "turn_context" ? L10n.text("Контекст запроса") : L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
            return
        }
        if source == "copilot" {
            let data = TranscriptJSON.object(record["data"])
            if type == "user.message" || type == "assistant.message" {
                var message = data
                message["role"] = type == "user.message" ? "user" : "assistant"
                decodeMessage(message, outer: record, raw: raw, timestamp: timestamp)
            } else if type == "tool.execution_start" {
                tool(name: data["toolName"] as? String, callID: data["toolCallId"] as? String,
                     input: data["arguments"], raw: raw, timestamp: timestamp)
            } else if type == "tool.execution_complete" {
                result(callID: data["toolCallId"] as? String, value: data["result"] ?? data["error"],
                       failed: data["success"] as? Bool == false, raw: raw, timestamp: timestamp)
            } else { addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp) }
            return
        }
        if source == "kimi" {
            let message = TranscriptJSON.object(record["message"])
            let payload = TranscriptJSON.object(message["payload"] ?? record["payload"])
            let wireType = message["type"] as? String ?? type
            switch wireType {
            case "TurnBegin":
                events.append(make(.user, text: TranscriptJSON.content(payload["user_input"]), raw: raw, timestamp: timestamp))
            case "ContentPart":
                let text = TranscriptJSON.content(payload)
                if events.last?.kind == .assistant {
                    events[events.count - 1].text += text
                    events[events.count - 1].attach(raw)
                } else { events.append(make(.assistant, text: text, raw: raw, timestamp: timestamp)) }
            case "ToolCall":
                let function = TranscriptJSON.object(payload["function"])
                tool(name: function["name"] as? String, callID: payload["id"] as? String,
                     input: function["arguments"], raw: raw, timestamp: timestamp)
            case "ToolResult":
                result(callID: payload["tool_call_id"] as? String, value: payload["return_value"], failed: false, raw: raw, timestamp: timestamp)
            default: decodeMessage(message.isEmpty ? record : message, outer: record, raw: raw, timestamp: timestamp)
            }
            return
        }
        if source == "grok" {
            let update = TranscriptJSON.object(record["update"])
            let message = update.isEmpty ? record : update
            let updateType = message["sessionUpdate"] as? String ?? ""
            if ["user_message_chunk", "agent_message_chunk"].contains(updateType) {
                let kind: TranscriptKind = updateType == "user_message_chunk" ? .user : .assistant
                let text = TranscriptJSON.content(message["content"])
                if events.last?.kind == kind {
                    events[events.count - 1].text += text
                    events[events.count - 1].attach(raw)
                } else { events.append(make(kind, text: text, raw: raw, timestamp: timestamp)) }
                return
            }
            if updateType == "tool_call" {
                tool(name: message["title"] as? String, callID: message["toolCallId"] as? String,
                     input: message["rawInput"], raw: raw, timestamp: timestamp)
                return
            }
            if updateType == "tool_call_update", ["completed", "failed"].contains(message["status"] as? String ?? "") {
                result(callID: message["toolCallId"] as? String, value: message["rawOutput"] ?? message["content"],
                       failed: message["status"] as? String == "failed", raw: raw, timestamp: timestamp)
                return
            }
            decodeMessage(message, outer: record, raw: raw, timestamp: timestamp)
            return
        }
        if source == "antigravity",
           ["USER_INPUT", "PLANNER_RESPONSE", "GENERIC", "SYSTEM_MESSAGE", "ERROR_MESSAGE", "CHECKPOINT"].contains(type) {
            switch type {
            case "USER_INPUT":
                antigravityPendingTools.removeAll()
                var body = TranscriptJSON.content(record["content"])
                if let media = record["media"] as? [Any], !media.isEmpty {
                    let label = L10n.text("Изображение")
                    let note = L10n.text("[\(label) — данные в исходной записи]")
                    body += (body.isEmpty ? "" : "\n\n") + note
                }
                if !body.isEmpty {
                    events.append(make(.user, text: body, raw: raw, timestamp: timestamp))
                } else {
                    addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                }
            case "PLANNER_RESPONSE":
                antigravityPendingTools.removeAll()
                let thinkingText = (record["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let content = TranscriptJSON.content(record["content"])
                let hasContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let toolCalls = record["tool_calls"] as? [[String: Any]] ?? []
                let errorText = (record["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let model = Self.cleanModel(record["model"] as? String)
                let effort = TranscriptEffort.extract(from: record, outer: record, model: model)
                let outputTokens = Self.int64(record["output_tokens"])
                let recordedThinkingTokens = Self.int64(record["thinking_tokens"] ?? record["reasoning_tokens"])
                let duration = Self.durationSeconds(ms: record["thinking_duration_ms"] ?? record["thinkingDurationMs"])
                let thinkingCandidate = TranscriptThinking(
                    text: thinkingText,
                    tokens: recordedThinkingTokens,
                    tokenSource: recordedThinkingTokens != nil ? .recorded : nil,
                    outputTokens: outputTokens,
                    durationSeconds: duration
                )
                let thinking = thinkingCandidate.isMeaningful ? thinkingCandidate : nil
                if hasContent {
                    var event = make(.assistant, text: content, raw: raw, timestamp: timestamp)
                    event.model = model
                    event.effort = effort
                    event.thinking = thinking
                    events.append(event)
                } else if let thinking {
                    var event = make(.thinking, raw: raw, timestamp: timestamp)
                    event.model = model
                    event.effort = effort
                    event.thinking = thinking
                    events.append(event)
                }
                for call in toolCalls {
                    let callID = "ag-tool-\(serial + 1)"
                    antigravityPendingTools.append(callID)
                    tool(name: call["name"] as? String, callID: callID, input: call["args"],
                         model: model, effort: effort, raw: raw, timestamp: timestamp)
                }
                if !errorText.isEmpty {
                    var event = make(.context, text: errorText, raw: raw, timestamp: timestamp)
                    event.title = L10n.text("Служебная запись")
                    event.isError = true
                    events.append(event)
                }
                if thinking == nil && !hasContent && toolCalls.isEmpty && errorText.isEmpty {
                    addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
                }
            case "GENERIC":
                let callID = antigravityPendingTools.isEmpty ? nil : antigravityPendingTools.removeFirst()
                let exitCode = (record["exit_code"] as? NSNumber)?.intValue
                let failed = (record["status"] as? String == "ERROR")
                    || ((record["error"] as? String)?.isEmpty == false)
                    || (exitCode != nil && exitCode != 0)
                result(callID: callID, value: record["content"] ?? record["error"], failed: failed, raw: raw, timestamp: timestamp)
            case "ERROR_MESSAGE":
                var event = make(.context, text: TranscriptJSON.content(record["error"] ?? record["content"]), raw: raw, timestamp: timestamp)
                event.title = L10n.text("Служебная запись")
                event.isError = true
                events.append(event)
            default:
                addContext(type == "SYSTEM_MESSAGE" ? L10n.text("Инструкции и контекст") : L10n.text("Служебное событие"),
                           raw: raw, timestamp: timestamp)
            }
            return
        }
        let nested = TranscriptJSON.object(record["message"])
        decodeMessage(nested.isEmpty ? record : nested, outer: record, raw: raw, timestamp: timestamp,
                      fallbackRole: record["role"] as? String ?? record["type"] as? String)
    }

    mutating func finish() -> [TranscriptEvent] {
        // Codex emits the same visible message in two event streams. Match by
        // occurrence count, not a global Set: repeated user prompts remain distinct.
        var matchedReasoning: [String: Int] = [:]
        for (key, event) in codexReasoningFallbacks {
            let occurrence = matchedReasoning[key, default: 0]
            if let indexes = codexReasonings[key], occurrence < indexes.count {
                let index = indexes[occurrence]
                matchedReasoning[key] = occurrence + 1
                for record in event.records { events[index].attach(record) }
            } else { events.append(event) }
        }
        codexReasoningFallbacks.removeAll()

        var matchedOccurrences: [String: Int] = [:]
        for (key, event) in codexFallbacks {
            let occurrence = matchedOccurrences[key, default: 0]
            if let indexes = codexMessages[key], occurrence < indexes.count {
                let index = indexes[occurrence]
                matchedOccurrences[key] = occurrence + 1
                for record in event.records { events[index].attach(record) }
            } else { events.append(event) }
        }
        codexFallbacks.removeAll()
        let ordered = events.sorted { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }
        return TranscriptToolDiagnostics.annotate(SessionTranscript(events: ordered)).events
    }

    private mutating func make(_ kind: TranscriptKind, text: String = "", raw: TranscriptRecord?, timestamp: Date?) -> TranscriptEvent {
        serial += 1
        let title: String
        switch kind {
        case .user: title = L10n.text("Вы")
        case .assistant: title = L10n.text("Ответ")
        case .thinking: title = L10n.text("Размышление")
        case .tool: title = L10n.text("Действие")
        case .context: title = L10n.text("Контекст")
        }
        var event = TranscriptEvent(id: String(serial), kind: kind, title: title, text: text, timestamp: timestamp)
        event.attach(raw)
        return event
    }

    private mutating func updateCodexContext(type: String, eventType: String?, payload: [String: Any]) {
        let turnID = payload["turn_id"] as? String
        if let turnID, type == "turn_context" || eventType == "task_started" {
            if codexTurns[turnID] == nil { codexTurns[turnID] = codexActive }
            codexActiveTurnID = turnID
        }
        let targetTurn = turnID ?? codexActiveTurnID
        if type == "turn_context" || eventType == "thread_settings_applied" {
            let settings = TranscriptJSON.object(payload["thread_settings"])
            var ctx = targetTurn.flatMap { codexTurns[$0] } ?? codexActive
            if let model = Self.cleanModel((settings["model"] ?? payload["model"]) as? String) {
                ctx.model = model
            }
            let rawEffort = (settings["effort"] ?? settings["reasoning_effort"]
                ?? payload["effort"] ?? payload["reasoning_effort"]
                ?? TranscriptJSON.object(payload["reasoning"])["effort"]) as? String
            if let effort = TranscriptEffort.normalize(rawEffort) ?? TranscriptEffort.fromModel(ctx.model) {
                ctx.effort = effort
            }
            if let targetTurn { codexTurns[targetTurn] = ctx }
            if targetTurn == codexActiveTurnID { codexActive = ctx }
        }
        if ["task_complete", "turn_aborted"].contains(eventType ?? ""),
           (turnID ?? codexActiveTurnID) == codexActiveTurnID {
            codexActiveTurnID = nil
        }
    }

    private func codexContext(for payload: [String: Any]) -> CodexContext {
        if let turnID = payload["turn_id"] as? String {
            return codexTurns[turnID] ?? CodexContext()
        }
        if let activeID = codexActiveTurnID, let ctx = codexTurns[activeID] {
            return ctx
        }
        return codexActive
    }

    private static func codexReasoningText(_ payload: [String: Any]) -> String {
        var parts: [String] = []
        if let summary = payload["summary"] as? [[String: Any]] {
            for item in summary {
                if let text = (item["text"] ?? item["summary_text"]) as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append(trimmed) }
                }
            }
        } else if let text = payload["summary"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(trimmed) }
        }
        if parts.isEmpty, let content = payload["content"] as? [[String: Any]] {
            for item in content {
                if let text = (item["text"] ?? item["reasoning"]) as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append(trimmed) }
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func cleanModel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != "<synthetic>" else { return nil }
        return trimmed
    }

    private static func int64(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        return TranscriptUsageParser.number(raw)
    }

    private static func durationSeconds(ms raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > 0, number.doubleValue <= 1_000_000_000_000 else { return nil }
        return number.doubleValue / 1000.0
    }

    private static func isThinkingBlock(_ block: [String: Any]) -> Bool {
        let blockType = block["type"] as? String ?? ""
        if ["thinking", "reasoning", "redacted_thinking"].contains(blockType) { return true }
        return block["thought"] as? Bool == true && block["text"] is String
    }

    private static func extractInlineThinking(
        blocks: [[String: Any]],
        message: [String: Any],
        outer: [String: Any]
    ) -> (thinking: TranscriptThinking?, sawThinkingBlock: Bool) {
        var textParts: [String] = []
        var encrypted = false
        var sawBlock = false
        for block in blocks {
            guard isThinkingBlock(block) else { continue }
            let blockType = block["type"] as? String ?? ""
            sawBlock = true
            if blockType == "redacted_thinking" {
                encrypted = true
                continue
            }
            if let text = (block["thinking"] ?? block["reasoning"] ?? block["text"]) as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    textParts.append(trimmed)
                } else if block["signature"] != nil || block["encrypted_content"] != nil || block["data"] != nil {
                    encrypted = true
                }
            } else if let summary = block["summary"] as? [[String: Any]] {
                let joined = summary.compactMap { ($0["text"] ?? $0["summary_text"]) as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                if !joined.isEmpty { textParts.append(joined) }
                if block["encrypted_content"] != nil { encrypted = true }
            } else if block["signature"] != nil || block["encrypted_content"] != nil {
                encrypted = true
            }
        }
        if textParts.isEmpty {
            for candidate in [message["reasoning_content"], message["reasoning"], outer["reasoning_content"]] {
                if let text = candidate as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { textParts.append(trimmed); break }
                }
            }
        }
        if textParts.isEmpty {
            let thoughtsVal = message["thoughts"] ?? outer["thoughts"]
            if let text = thoughtsVal as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { textParts.append(trimmed) }
            } else if let items = thoughtsVal as? [[String: Any]] {
                let formatted = items.compactMap { item -> String? in
                    let subject = (item["subject"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let desc = ((item["description"] ?? item["text"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    switch (subject?.isEmpty == false ? subject : nil, desc?.isEmpty == false ? desc : nil) {
                    case let (s?, d?): return "\(s): \(d)"
                    case let (s?, nil): return s
                    case let (nil, d?): return d
                    case (nil, nil): return nil
                    }
                }
                if !formatted.isEmpty { textParts.append(formatted.joined(separator: "\n\n")) }
            }
        }

        let usage = TranscriptJSON.object(message["usage"])
        let usageMetadata = TranscriptJSON.object(outer["usageMetadata"] ?? message["usageMetadata"])
        let outDetails = TranscriptJSON.object(usage["output_tokens_details"])
        let compDetails = TranscriptJSON.object(usage["completion_tokens_details"])
        let outerTokens = TranscriptJSON.object(outer["tokens"])
        let thinkingTokenCandidates: [Any?] = [
            outDetails["thinking_tokens"],
            compDetails["reasoning_tokens"],
            usage["thinking_tokens"],
            usage["reasoning_tokens"],
            usageMetadata["thoughtsTokenCount"],
            outerTokens["thoughts"],
            outerTokens["reasoning"],
            outerTokens["thoughts_tokens"],
            outerTokens["reasoning_tokens"]
        ]
        let recordedTokens = thinkingTokenCandidates.compactMap { int64($0) }.first
        let outputTokenCandidates: [Any?] = [
            usage["output_tokens"],
            usage["completion_tokens"],
            usageMetadata["candidatesTokenCount"],
            outerTokens["output"],
            outerTokens["candidates"]
        ]
        let outputTokens = outputTokenCandidates.compactMap { int64($0) }.first
        let duration = durationSeconds(ms: outer["thinkingDurationMs"] ?? message["thinkingDurationMs"])
        let combined = textParts.joined(separator: "\n\n")
        if combined.isEmpty && !encrypted && (recordedTokens ?? 0) <= 0 && duration == nil {
            return (nil, sawBlock)
        }
        let candidate = TranscriptThinking(
            text: combined,
            isEncrypted: encrypted || (combined.isEmpty && (recordedTokens ?? 0) > 0),
            tokens: (recordedTokens ?? 0) > 0 ? recordedTokens : nil,
            tokenSource: (recordedTokens ?? 0) > 0 ? .recorded : nil,
            outputTokens: outputTokens,
            durationSeconds: duration
        )
        return (candidate.isMeaningful ? candidate : nil, sawBlock)
    }

    private func claudeResponseKey(outer: [String: Any], message: [String: Any]) -> String? {
        guard source == "claude" else { return nil }
        let req = outer["requestId"] as? String ?? ""
        let msg = message["id"] as? String ?? ""
        guard !req.isEmpty || !msg.isEmpty else { return nil }
        return "\(origin ?? "")|\(req)|\(msg)"
    }

    private mutating func decodeMessage(
        _ message: [String: Any],
        outer: [String: Any] = [:],
        raw: TranscriptRecord?,
        timestamp: Date?,
        fallbackRole: String? = nil,
        defaultModel: String? = nil,
        defaultEffort: String? = nil
    ) {
        let type = message["type"] as? String ?? ""
        let role = message["role"] as? String ?? fallbackRole ?? type
        let timestamp = timestamp ?? TranscriptJSON.date(message["timestamp"] ?? TranscriptJSON.object(message["time"])["created"])
        let model = Self.cleanModel(
            message["model"] as? String
                ?? message["modelID"] as? String
                ?? outer["model"] as? String
                ?? outer["requestedModel"] as? String
        ) ?? defaultModel
        let effort = TranscriptEffort.extract(from: message, outer: outer, model: model) ?? defaultEffort
        if ["function_call", "custom_tool_call"].contains(type) {
            tool(name: message["name"] as? String, callID: message["call_id"] as? String,
                 input: message["arguments"] ?? message["input"], model: model, effort: effort, raw: raw, timestamp: timestamp)
            return
        }
        if ["function_call_output", "custom_tool_call_output"].contains(type) {
            result(callID: message["call_id"] as? String, value: message["output"],
                   failed: source == "codex" && (TranscriptCodexFailure.recorded(in: message)
                       || TranscriptCodexFailure.output(message["output"])), raw: raw, timestamp: timestamp)
            return
        }
        if ["tool", "toolResult", "function"].contains(role) {
            result(callID: message["tool_call_id"] as? String ?? message["toolCallId"] as? String,
                   value: message["content"] ?? message["output"], failed: message["isError"] as? Bool == true,
                   raw: raw, timestamp: timestamp)
            return
        }
        let kind: TranscriptKind
        switch role {
        case "user", "human": kind = .user
        case "assistant", "model", "gemini", "ai": kind = .assistant
        default: kind = .context
        }
        let content = message["content"] ?? message["parts"] ?? message["text"]
        let blocks: [[String: Any]]
        if let array = content as? [[String: Any]] { blocks = array }
        else if let block = content as? [String: Any] { blocks = [block] }
        else { blocks = content == nil ? [] : [["type": "text", "text": TranscriptJSON.content(content)]] }
        var body = ""
        var messageText = ""
        var pending: [[String: Any]] = []
        for block in blocks {
            let blockType = block["type"] as? String ?? "text"
            if Self.isThinkingBlock(block) {
                continue
            } else if ["tool_use", "tool_call", "toolCall", "tool_result", "tool"].contains(blockType)
                || block["functionCall"] != nil || block["functionResponse"] != nil {
                pending.append(block)
            } else if ["text", "input_text", "output_text"].contains(blockType), let text = block["text"] as? String {
                body += (body.isEmpty ? "" : "\n\n") + text
                messageText += (messageText.isEmpty ? "" : "\n\n") + text
            } else {
                let label = ["image", "input_image", "image_url"].contains(blockType) ? L10n.text("Изображение") : L10n.text("Вложение · \(blockType)")
                let name = block["filename"] as? String ?? block["path"] as? String ?? block["url"] as? String
                let description = name.map { $0.hasPrefix("data:") ? label : "\(label): \($0)" } ?? label
                body += (body.isEmpty ? "" : "\n\n") + L10n.text("[\(description) — данные в исходной записи]")
            }
        }

        let inlineThinking = kind == .assistant
            ? Self.extractInlineThinking(blocks: blocks, message: message, outer: outer)
            : (thinking: nil, sawThinkingBlock: false)
        let responseKey = kind == .assistant ? claudeResponseKey(outer: outer, message: message) : nil

        if !body.isEmpty {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let isEnvironment = source == "codex" && kind == .user &&
                trimmed.hasPrefix("<environment_context>") && trimmed.hasSuffix("</environment_context>")
            let targetKind = isEnvironment ? .context : kind

            if targetKind == .assistant,
               let responseKey,
               let idx = claudeThinkingByResponse[responseKey],
               idx == events.count - 1,
               events[idx].kind == .thinking {
                events[idx].kind = .assistant
                events[idx].title = L10n.text("Ответ")
                events[idx].text = body
                events[idx].model = model ?? events[idx].model
                events[idx].effort = effort ?? events[idx].effort
                if let newThinking = inlineThinking.thinking {
                    events[idx].thinking = events[idx].thinking?.merged(with: newThinking) ?? newThinking
                }
                events[idx].attach(raw)
                claudeThinkingByResponse.removeValue(forKey: responseKey)
            } else if targetKind == .assistant,
                      source == "codex",
                      let idx = events.indices.last,
                      events[idx].kind == .thinking,
                      events[idx].origin == raw?.origin.map({ ($0 as NSString).lastPathComponent }) {
                events[idx].kind = .assistant
                events[idx].title = L10n.text("Ответ")
                events[idx].text = body
                events[idx].model = model ?? events[idx].model
                events[idx].effort = effort ?? events[idx].effort
                if let newThinking = inlineThinking.thinking {
                    events[idx].thinking = events[idx].thinking?.merged(with: newThinking) ?? newThinking
                }
                events[idx].attach(raw)
                codexMessages[TranscriptKind.assistant.rawValue + messageText, default: []].append(idx)
            } else {
                var event = make(targetKind, text: body, raw: raw, timestamp: timestamp)
                if targetKind == .assistant {
                    event.model = model
                    event.effort = effort
                    event.thinking = inlineThinking.thinking
                }
                if isEnvironment { event.title = L10n.text("Окружение сессии") }
                if kind == .context { event.title = ["system", "developer"].contains(role) ? L10n.text("Инструкции и контекст") : L10n.text("Служебная запись") }
                // Match the wire text, independent of translated attachment labels.
                if source == "codex", kind != .context { codexMessages[kind.rawValue + messageText, default: []].append(events.count) }
                events.append(event)
            }
        } else if let thinking = inlineThinking.thinking {
            if let responseKey,
               let idx = claudeThinkingByResponse[responseKey],
               idx == events.count - 1,
               events[idx].kind == .thinking {
                events[idx].thinking = events[idx].thinking?.merged(with: thinking) ?? thinking
                events[idx].model = model ?? events[idx].model
                events[idx].effort = effort ?? events[idx].effort
                events[idx].attach(raw)
            } else {
                var event = make(.thinking, raw: raw, timestamp: timestamp)
                event.model = model
                event.effort = effort
                event.thinking = thinking
                if let responseKey { claudeThinkingByResponse[responseKey] = events.count }
                events.append(event)
            }
        } else if inlineThinking.sawThinkingBlock {
            addContext(L10n.text("Дополнительный контекст"), raw: raw, timestamp: timestamp)
        }

        for block in pending {
            let blockType = block["type"] as? String ?? ""
            if blockType == "tool_result" || block["functionResponse"] != nil {
                let response = TranscriptJSON.object(block["functionResponse"])
                result(callID: block["tool_use_id"] as? String ?? response["id"] as? String,
                       value: block["content"] ?? response["response"], failed: block["is_error"] as? Bool == true,
                       raw: raw, timestamp: timestamp)
            } else {
                let function = TranscriptJSON.object(block["functionCall"])
                let state = TranscriptJSON.object(block["state"])
                let callID = block["id"] as? String ?? block["callID"] as? String ?? function["id"] as? String ?? "inline-\(serial)"
                tool(name: block["name"] as? String ?? block["tool"] as? String ?? function["name"] as? String,
                     callID: callID, input: block["input"] ?? block["arguments"] ?? state["input"] ?? function["args"],
                     model: model, effort: effort, raw: raw, timestamp: timestamp)
                if let output = state["output"] ?? state["error"] {
                    result(callID: callID, value: output, failed: state["status"] as? String == "error", raw: nil, timestamp: timestamp)
                }
            }
        }
        let toolCalls = message["toolCalls"] as? [[String: Any]] ?? message["tool_calls"] as? [[String: Any]] ?? []
        for call in toolCalls {
            let function = TranscriptJSON.object(call["function"])
            let id = call["id"] as? String ?? "inline-\(serial)"
            tool(name: call["name"] as? String ?? function["name"] as? String, callID: id,
                 input: call["args"] ?? call["arguments"] ?? function["arguments"],
                 model: model, effort: effort, raw: raw, timestamp: timestamp)
            if let output = call["result"] {
                result(callID: id, value: output, failed: call["status"] as? String == "error", raw: nil, timestamp: timestamp)
            }
        }
        if body.isEmpty && inlineThinking.thinking == nil && !inlineThinking.sawThinkingBlock && pending.isEmpty && toolCalls.isEmpty {
            addContext(L10n.text("Служебное событие"), raw: raw, timestamp: timestamp)
        }
    }

    private mutating func tool(name: String?, callID: String?, input: Any?, model: String? = nil, effort: String? = nil, raw: TranscriptRecord?, timestamp: Date?) {
        var event = make(.tool, raw: raw, timestamp: timestamp)
        event.title = name ?? L10n.text("Вызов инструмента")
        event.model = model
        event.effort = effort
        event.callID = callID
        event.input = TranscriptJSON.render(input)
        event.timing = .init(kind: .tool, start: timestamp, status: .incomplete)
        if let callID {
            let key = ToolKey(origin: origin, id: callID)
            if pendingTools.removeValue(forKey: key) != nil { ambiguousTools.insert(key) }
            if !ambiguousTools.contains(key) { pendingTools[key] = events.count }
        }
        events.append(event)
    }
    private mutating func result(callID: String?, value: Any?, failed: Bool, raw: TranscriptRecord?, timestamp: Date?) {
        if let callID, let index = pendingTools.removeValue(forKey: .init(origin: origin, id: callID)) {
            events[index].output = TranscriptJSON.content(value)
            events[index].isError = failed
            events[index].hasResult = true
            events[index].attach(raw)
            // Inline results share the message timestamp: that is not a measured zero-duration call.
            events[index].timing = .init(kind: .tool, start: raw == nil ? nil : events[index].timestamp,
                                        end: raw == nil ? nil : timestamp)
        } else {
            var event = make(.tool, raw: raw, timestamp: timestamp)
            event.title = L10n.text("Результат инструмента")
            event.output = TranscriptJSON.content(value)
            event.callID = callID
            event.isError = failed
            event.hasResult = true
            event.isToolResultOnly = true
            events.append(event)
        }
    }
    private mutating func addContext(_ title: String, raw: TranscriptRecord?, timestamp: Date?) {
        var event = make(.context, raw: raw, timestamp: timestamp)
        event.title = title
        events.append(event)
    }
}

/// Read explicit outcome metadata, never arbitrary words in a command's output.
enum TranscriptCodexFailure {
    static func recorded(in fields: [String: Any]) -> Bool {
        if fields["isError"] as? Bool == true || fields["is_error"] as? Bool == true
            || fields["success"] as? Bool == false { return true }
        if let status = fields["status"] as? String, ["failed", "error", "declined"].contains(status.lowercased()) { return true }
        for key in ["exit_code", "exitCode"] {
            if let code = fields[key] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(),
               code.doubleValue.isFinite, code.doubleValue.rounded() == code.doubleValue, code.doubleValue != 0 { return true }
        }
        return false
    }

    static func output(_ value: Any?) -> Bool {
        if let fields = value as? [String: Any] {
            return recorded(in: fields) || recorded(in: TranscriptJSON.object(fields["metadata"]))
        }
        guard let text = value as? String else { return false }
        if let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
            return output(fields)
        }
        // Older shell tools serialize their exit status in a header before the
        // output body. A matching line printed by the command itself is not evidence.
        let lines = text.prefix(4096).components(separatedBy: .newlines)
        guard let boundary = lines.firstIndex(where: { $0 == "Output:" || $0 == "Final output:" }) else { return false }
        for line in lines[..<boundary] {
            for prefix in ["Process exited with code ", "Exit code: "] where line.hasPrefix(prefix) {
                if let code = Int(line.dropFirst(prefix.count)), code != 0 { return true }
            }
        }
        return false
    }
}
