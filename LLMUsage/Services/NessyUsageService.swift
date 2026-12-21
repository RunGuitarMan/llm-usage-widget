import Darwin
import Foundation

struct NessyAPICall: Sendable {
    var sessionID: String
    var dedupKey: String
    var timestamp: Date
    var model: String
    var uncachedInput: Int64
    var cachedInput: Int64
    var output: Int64
    var thoughts: Int64
    var projectPath: String?
}

private final class NessyFileMemo: @unchecked Sendable {
    static let shared = NessyFileMemo()

    struct StatKey: Hashable, Sendable {
        var path: String
        var dev: Int32
        var ino: UInt64
        var size: Int64
        var mtimeSec: Int
        var mtimeNsec: Int
        var ctimeSec: Int
        var ctimeNsec: Int

        static func of(_ url: URL) -> StatKey? {
            var st = Darwin.stat()
            guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            return StatKey(
                path: url.path,
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                ctimeSec: st.st_ctimespec.tv_sec,
                ctimeNsec: st.st_ctimespec.tv_nsec
            )
        }
    }

    struct Entry: Sendable {
        var calls: [NessyAPICall]
        var models: Set<String>
    }

    private let lock = NSLock()
    private var entries: [StatKey: Entry] = [:]
    private var order: [StatKey] = []
    private let maxEntries = 512

    func get(_ key: StatKey) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    func set(_ key: StatKey, entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        if entries[key] == nil {
            if order.count >= maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            order.append(key)
        }
        entries[key] = entry
    }
}

/// Reads Nessy CLI JSONL session logs (`~/.nessy/projects/<sanitized-cwd>/chats/<sessionId>.jsonl`).
/// Counts strictly `system` / `ui_telemetry` / `nessy.api_response` (and legacy `nessy-cli.api_response`)
/// with `status_code == 200` so duplicate `assistant.usageMetadata` and failed calls are never double-counted.
enum NessyUsageService {
    private static let apiResponseNeedle = Data(".api_response".utf8)
    private static let modelNeedle = Data("\"model\"".utf8)
    private static let skippedDirectories: Set<String> = [
        "history", "usage", "tmp", "node_modules", ".git", "plugins", "skills", "cache", "debug", "backups", "memory", "memories"
    ]

    static func isAPIResponseEvent(_ name: String?) -> Bool {
        name == "nessy.api_response" || name == "nessy-cli.api_response"
    }

    static func isToolCallEvent(_ name: String?) -> Bool {
        name == "nessy.tool_call" || name == "nessy-cli.tool_call"
    }

    static func isAPIErrorEvent(_ name: String?) -> Bool {
        name == "nessy.api_error" || name == "nessy-cli.api_error"
    }

    static func isHTTP200(_ raw: Any?) -> Bool {
        guard let raw, !(raw is NSNull) else { return false }
        if TranscriptUsageParser.number(raw) == 200 { return true }
        if let text = raw as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) == "200" }
        return false
    }

    static func roots(
        home: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let resolvedHome = home ?? environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        for key in ["NESSY_DATA_DIR", "NESSY_HOME"] {
            if let configured = environment[key], !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var seen = Set<String>()
                return configured.split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                    .filter { seen.insert($0.standardizedFileURL.path).inserted }
            }
        }
        return [resolvedHome.appendingPathComponent(".nessy", isDirectory: true)]
    }

    static func discoverChatFiles(roots: [URL]) -> [(file: URL, projectHint: String?)] {
        let fm = FileManager.default
        var results: [(file: URL, projectHint: String?)] = []
        var seenPaths = Set<String>()
        func appendFile(_ url: URL, projectHint: String?) {
            guard url.pathExtension == "jsonl",
                  !url.lastPathComponent.hasSuffix(".runtime.json"),
                  !["history.jsonl", "usage_record.jsonl"].contains(url.lastPathComponent),
                  seenPaths.insert(url.standardizedFileURL.path).inserted else { return }
            results.append((url, projectHint))
        }

        for root in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let projectsDir = root.appendingPathComponent("projects", isDirectory: true)
            let scanBase = (fm.fileExists(atPath: projectsDir.path, isDirectory: &isDir) && isDir.boolValue) ? projectsDir : root
            let scanningProjects = scanBase == projectsDir
            guard let enumerator = fm.enumerator(
                at: scanBase,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [],
                errorHandler: { _, _ in true }
            ) else { continue }
            var inspected = 0
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) else { continue }
                if values.isDirectory == true {
                    if skippedDirectories.contains(url.lastPathComponent) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                inspected += 1
                if inspected > 30_000 { break }
                let hint: String?
                if scanningProjects {
                    let rel = url.standardizedFileURL.path.dropFirst(projectsDir.standardizedFileURL.path.count)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    hint = rel.split(separator: "/").first.map(String.init)
                } else {
                    let parent = url.deletingLastPathComponent()
                    hint = parent.lastPathComponent == "chats" ? parent.deletingLastPathComponent().lastPathComponent : nil
                }
                appendFile(url, projectHint: hint)
            }
        }
        return results.sorted { lhs, rhs in
            let lChats = lhs.file.deletingLastPathComponent().lastPathComponent == "chats"
            let rChats = rhs.file.deletingLastPathComponent().lastPathComponent == "chats"
            if lChats != rChats { return lChats }
            return lhs.file.path < rhs.file.path
        }
    }

    static func discoverModels(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Set<String> {
        let files = discoverChatFiles(roots: roots(environment: environment))
        var models = Set<String>()
        for item in files.prefix(2_000) {
            if let entry = try? readFile(item.file, projectHint: item.projectHint) {
                models.formUnion(entry.models)
            }
        }
        return models
    }

    static func fetchSessions(
        day: UsageDay,
        environment: [String: String],
        customPricing: CustomPricingPolicy,
        catalogPrices: ClaudePricingOverrides
    ) async throws -> (sessions: [UsageSession], discoveredModels: Set<String>) {
        let task = Task.detached(priority: .userInitiated) { () throws -> ([UsageSession], Set<String>) in
            let discoveredFiles = discoverChatFiles(roots: roots(environment: environment))
            guard !discoveredFiles.isEmpty else { return ([], []) }

            var allModels = Set<String>()
            struct Accumulator {
                var rawID: String
                var seenKeys = Set<String>()
                var byModel: [String: TokenUsage] = [:]
                var lastActivity: Date?
                var projectPath: String?
            }
            var sessionsByID: [String: Accumulator] = [:]

            for (file, projectHint) in discoveredFiles {
                try Task.checkCancellation()
                guard let parsed = try? readFile(file, projectHint: projectHint) else { continue }
                allModels.formUnion(parsed.models)
                for call in parsed.calls {
                    guard call.timestamp >= day.date && call.timestamp < day.end else { continue }
                    var acc = sessionsByID[call.sessionID] ?? Accumulator(rawID: call.sessionID, projectPath: call.projectPath)
                    guard acc.seenKeys.insert(call.dedupKey).inserted else { continue }
                    if let cwd = call.projectPath, !cwd.isEmpty { acc.projectPath = cwd }
                    if acc.lastActivity == nil || call.timestamp > acc.lastActivity! {
                        acc.lastActivity = call.timestamp
                    }
                    let rawCallUsage = TokenUsage(
                        input: call.uncachedInput,
                        output: call.output,
                        cacheCreate: 0,
                        cacheRead: call.cachedInput,
                        cost: 0,
                        additional: call.thoughts,
                        costIsIncomplete: false
                    )
                    let pricedUsage = price(
                        model: call.model,
                        usage: rawCallUsage,
                        customPricing: customPricing,
                        catalogPrices: catalogPrices
                    )
                    acc.byModel[call.model, default: .zero] = acc.byModel[call.model, default: .zero] + pricedUsage
                    sessionsByID[call.sessionID] = acc
                }
            }

            var sessions: [UsageSession] = []
            sessions.reserveCapacity(sessionsByID.count)
            for (rawID, acc) in sessionsByID {
                let breakdowns = acc.byModel.keys.sorted().map { model in
                    ModelUsage(id: model, usage: acc.byModel[model]!)
                }
                let totalUsage = breakdowns.reduce(TokenUsage.zero) { $0 + $1.usage }
                guard totalUsage.total > 0 else { continue }
                let incomplete = breakdowns.contains { $0.usage.costIsIncomplete == true }
                var usage = totalUsage
                usage.costIsIncomplete = incomplete
                var session = UsageSession(
                    id: UsageSource.sessionID(agent: "nessy", rawID: rawID),
                    models: breakdowns.map(\.id),
                    usage: usage,
                    lastActivity: acc.lastActivity,
                    activityHasTime: true,
                    projectPath: acc.projectPath,
                    modelBreakdowns: breakdowns,
                    agent: "nessy",
                    originalID: rawID,
                    costReasons: incomplete ? [.missingPrice] : nil
                )
                if incomplete {
                    let unpricedParts = breakdowns.filter { $0.usage.costIsIncomplete == true }
                    let unpricedModels = unpricedParts.map(\.id).filter { !$0.isEmpty }
                    let unpricedTokens = unpricedParts.reduce(Int64(0)) { $0 + $1.usage.total }
                    session.costDiagnostics = [
                        SessionCostDiagnostic(
                            sessionShortID: session.shortID,
                            sourceID: "nessy",
                            reason: .missingPrice,
                            models: unpricedModels.isEmpty ? session.models : unpricedModels,
                            unpricedTokens: max(0, unpricedTokens),
                            countedCost: max(0, usage.cost)
                        )
                    ]
                }
                sessions.append(session)
            }
            sessions.sort {
                let left = $0.lastActivity ?? .distantPast
                let right = $1.lastActivity ?? .distantPast
                return left == right ? $0.id < $1.id : left > right
            }
            return (sessions, allModels)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    static func price(
        model: String,
        usage: TokenUsage,
        customPricing: CustomPricingPolicy,
        catalogPrices: ClaudePricingOverrides
    ) -> TokenUsage {
        let raw = usage.reported
        guard raw.total > 0 else {
            var zero = raw
            zero.cost = 0
            zero.costIsIncomplete = false
            return zero
        }
        if let tariff = customPricing.tariff(for: model) {
            var priced = raw
            priced.cost = tariff.cost(for: raw)
            priced.costIsIncomplete = false
            return priced
        }
        if let rates = lookupCatalogRates(model: model, catalogPrices: catalogPrices),
           let inputRate = rates["inputCostPerToken"],
           let outputRate = rates["outputCostPerToken"] {
            let cacheReadRate = rates["cacheReadInputTokenCost"] ?? (inputRate * 0.1)
            let cacheWriteRate = rates["cacheCreationInputTokenCost"] ?? (inputRate * 1.25)
            let total = Double(max(0, raw.input)) * inputRate
                + Double(max(0, raw.output)) * outputRate
                + Double(max(0, raw.cacheRead)) * cacheReadRate
                + Double(max(0, raw.cacheCreate)) * cacheWriteRate
                + Double(max(0, raw.additional ?? 0)) * outputRate
            var priced = raw
            priced.cost = total.isFinite && total >= 0 ? total : 0
            priced.costIsIncomplete = false
            return priced
        }
        var incomplete = raw
        incomplete.cost = 0
        incomplete.costIsIncomplete = true
        return incomplete
    }

    private static func lookupCatalogRates(
        model: String,
        catalogPrices: ClaudePricingOverrides
    ) -> [String: Double]? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = catalogPrices[trimmed] { return exact }
        let lower = trimmed.lowercased()
        if let lowerMatch = catalogPrices[lower] { return lowerMatch }
        // Do not strip `tgpt/` into a paid third-party model if the user explicitly disabled the tgpt rule.
        guard !CustomPricingPolicy.isTGPTModel(lower) else { return nil }
        if let suffix = lower.split(separator: "/").last.map(String.init), suffix != lower {
            for candidate in [suffix, "qwen/\(suffix)", "alibaba/\(suffix)", "deepseek/\(suffix)"] {
                if let found = catalogPrices[candidate] { return found }
            }
        }
        return nil
    }

    private static func readFile(_ url: URL, projectHint: String?) throws -> NessyFileMemo.Entry {
        if let statKey = NessyFileMemo.StatKey.of(url), let cached = NessyFileMemo.shared.get(statKey) {
            return cached
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= TranscriptService.maximumBytes else {
            return .init(calls: [], models: [])
        }
        let fallbackDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? Date(timeIntervalSince1970: 0)
        let defaultSessionID = url.deletingPathExtension().lastPathComponent
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var calls: [NessyAPICall] = []
        var models = Set<String>()
        var latestCwd: String? = nil
        var pending = Data()

        func consume(_ line: Data) {
            guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
            let hasAPIResponse = line.range(of: apiResponseNeedle) != nil
            guard hasAPIResponse || latestCwd == nil || line.range(of: modelNeedle) != nil else { return }
            autoreleasepool {
                guard let root = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
                if let cwd = (root["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
                    latestCwd = cwd
                }
                if let assistantModel = (root["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !assistantModel.isEmpty {
                    models.insert(assistantModel)
                }
                guard hasAPIResponse,
                      root["type"] as? String == "system",
                      root["subtype"] as? String == "ui_telemetry",
                      let systemPayload = root["systemPayload"] as? [String: Any],
                      let uiEvent = systemPayload["uiEvent"] as? [String: Any],
                      isAPIResponseEvent(uiEvent["event.name"] as? String) else { return }

                let rawModel = (uiEvent["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !rawModel.isEmpty { models.insert(rawModel) }
                guard isHTTP200(uiEvent["status_code"]) else { return }

                guard let rawInput = uiEvent["input_token_count"].flatMap(TranscriptUsageParser.number),
                      let output = uiEvent["output_token_count"].flatMap(TranscriptUsageParser.number) else { return }
                let rawCached: Int64
                if let val = uiEvent["cached_content_token_count"], !(val is NSNull) {
                    guard let parsed = TranscriptUsageParser.number(val) else { return }
                    rawCached = parsed
                } else {
                    rawCached = 0
                }
                let thoughts: Int64
                if let val = uiEvent["thoughts_token_count"], !(val is NSNull) {
                    guard let parsed = TranscriptUsageParser.number(val) else { return }
                    thoughts = parsed
                } else {
                    thoughts = 0
                }
                let rawTotal: Int64?
                if let val = uiEvent["total_token_count"], !(val is NSNull) {
                    guard let parsed = TranscriptUsageParser.number(val) else { return }
                    rawTotal = parsed
                } else {
                    rawTotal = nil
                }

                let cached = min(rawInput, rawCached)
                let uncachedInput = rawInput - cached
                let extraThoughts = max(thoughts, rawTotal.map { max(0, $0 - uncachedInput - cached - output) } ?? thoughts)
                guard uncachedInput + cached + output + extraThoughts > 0 else { return }

                let timestamp = (uiEvent["event.timestamp"] as? String).flatMap(FastISO8601.parse)
                    ?? (root["timestamp"] as? String).flatMap(FastISO8601.parse)
                    ?? fallbackDate
                let sessionID = (root["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveSessionID = (sessionID?.isEmpty == false ? sessionID! : defaultSessionID)
                let model = rawModel.isEmpty ? "unknown" : rawModel
                let responseID = (uiEvent["response_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let uuid = (root["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let dedupKey: String
                if !responseID.isEmpty {
                    dedupKey = "r:" + responseID
                } else if !uuid.isEmpty {
                    dedupKey = "u:" + uuid
                } else {
                    dedupKey = "f:\(timestamp.timeIntervalSince1970)|\(model)|\(uncachedInput)|\(cached)|\(output)|\(extraThoughts)"
                }

                calls.append(NessyAPICall(
                    sessionID: effectiveSessionID,
                    dedupKey: dedupKey,
                    timestamp: timestamp,
                    model: model,
                    uncachedInput: uncachedInput,
                    cachedInput: cached,
                    output: output,
                    thoughts: extraThoughts,
                    projectPath: latestCwd ?? projectHint
                ))
            }
        }

        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 10) {
                let length = newline - start
                if length <= 16 * 1024 * 1024 {
                    consume(Data(pending[start..<newline]))
                }
                start = newline + 1
            }
            pending = Data(pending[start...])
            if pending.count > 16 * 1024 * 1024 {
                pending.removeAll(keepingCapacity: false)
            }
        }
        if !pending.isEmpty && pending.count <= 16 * 1024 * 1024 {
            consume(pending)
        }
        if let cwd = latestCwd {
            for idx in calls.indices where calls[idx].projectPath == nil || calls[idx].projectPath == projectHint {
                calls[idx].projectPath = cwd
            }
        }

        let entry = NessyFileMemo.Entry(calls: calls, models: models)
        if let statKey = NessyFileMemo.StatKey.of(url) {
            NessyFileMemo.shared.set(statKey, entry: entry)
        }
        return entry
    }
}
