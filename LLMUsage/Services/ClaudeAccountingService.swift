import CryptoKit
import Darwin
import Foundation

private final class ClaudeAccountingMemo: @unchecked Sendable {
    static let shared = ClaudeAccountingMemo()

    struct FileStat: Equatable, Hashable, Sendable {
        var path: String
        var dev: Int32
        var ino: UInt64
        var size: Int64
        var mtimeSec: Int
        var mtimeNsec: Int
        var ctimeSec: Int
        var ctimeNsec: Int

        static func of(_ url: URL) -> FileStat? {
            var st = Darwin.stat()
            guard Darwin.lstat(url.path, &st) == 0 else { return nil }
            return FileStat(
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

    struct SessionKey: Equatable, Hashable, Sendable {
        var dayKey: String
        var sessionRawID: String
        var files: [FileStat]
        var executable: FileStat
        var tariffKey: String
        var telemetryFailed: Bool
        var telemetryDigest: String
    }

    private struct SessionEntry {
        var baseline: UsageSession
        var reconciled: UsageSession
    }

    struct PreparedTariff: Sendable {
        var claudeTariff: Data?
        var rates: [String: [String: Double]]
    }

    private let lock = NSLock()
    private var entries: [SessionKey: SessionEntry] = [:]
    private var order: [SessionKey] = []
    private let maxEntries = 256
    private var cachedTariffKey: String?
    private var cachedTariff: PreparedTariff?

    static func telemetryDigest(_ events: [ClaudeTelemetryEvent]) -> String {
        guard !events.isEmpty else { return "" }
        var hasher = SHA256()
        var count = UInt64(events.count).littleEndian
        withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
        for event in events {
            hasher.update(data: Data(event.fingerprint.utf8))
        }
        return HexDigest.encode(hasher.finalize())
    }

    func lookup(_ key: SessionKey, baseline: UsageSession) -> UsageSession? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key], entry.baseline == baseline else { return nil }
        return entry.reconciled
    }

    func store(_ key: SessionKey, baseline: UsageSession, reconciled: UsageSession) {
        guard reconciled.costReasons?.contains(.calculationFailed) != true else { return }
        lock.lock(); defer { lock.unlock() }
        if entries[key] == nil {
            if order.count >= maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            order.append(key)
        }
        entries[key] = SessionEntry(baseline: baseline, reconciled: reconciled)
    }

    func tariff(key: String, configuration: Data) -> PreparedTariff {
        lock.lock()
        if cachedTariffKey == key, let cachedTariff {
            lock.unlock()
            return cachedTariff
        }
        lock.unlock()

        let configs = try? TranscriptPricingArchive.configurations(configuration: configuration)
        let claudeTariff = configs.flatMap { try? JSONSerialization.data(withJSONObject: $0["claude"] ?? [String: Any](), options: [.sortedKeys]) }
        let rates = claudeTariff.map(ClaudeTelemetryReconciler.rates) ?? [:]
        let prepared = PreparedTariff(claudeTariff: claudeTariff, rates: rates)

        lock.lock()
        cachedTariffKey = key
        cachedTariff = prepared
        lock.unlock()
        return prepared
    }
}

/// Reconcile the CLI baseline with validated snapshots and local API telemetry.
/// Only numeric requests enter the isolated pricing invocation.
struct ClaudeAccountingService: Sendable {
    var environment: [String: String]
    var runner = ProcessRunner(timeout: 90)
    var telemetryEvents: [String: [ClaudeTelemetryEvent]] = [:]
    var telemetryFailed = false

    func reconcile(_ original: UsageSnapshot, executable: URL, configuration: Data, pricingKey: String? = nil) async throws -> UsageSnapshot {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let signpost = PerformanceWatchdog.shared.signposter.beginInterval("ClaudeAccounting")
        var cacheHits = 0
        var cacheMisses = 0
        defer {
            PerformanceWatchdog.shared.signposter.endInterval("ClaudeAccounting", signpost)
            PerformanceWatchdog.shared.recordAccounting(
                durationMS: PerformanceWatchdog.monotonicMS(since: startedAt),
                cacheHits: cacheHits,
                cacheMisses: cacheMisses
            )
        }
        var result = original
        let reader = TranscriptService(environment: environment)
        let roots = reader.roots(for: "claude")
        let datedTelemetry = Set(telemetryEvents.compactMap { sid, events in
            ClaudeTelemetrySanitizer.session(sid) == sid && events.contains(where: {
                $0.sessionID == sid && $0.kind == .apiRequest && $0.timestamp.map { $0 >= original.day.date && $0 < original.day.end } == true
            }) ? sid : nil
        })
        let originalIDs = Set(original.sessions.filter { $0.sourceID == "claude" }.map(\.rawID))
        let wanted = originalIDs.union(datedTelemetry)
        guard !wanted.isEmpty else { return result }
        let files = try await Self.background { () -> [String: [URL]] in
            var files: [String: [URL]] = [:]
            for root in roots {
                let projects = root.appendingPathComponent("projects")
                let directories = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
                for project in directories.prefix(30_000) {
                    try Task.checkCancellation()
                    let entries = (try? FileManager.default.contentsOfDirectory(at: project, includingPropertiesForKeys: nil)) ?? []
                    for file in entries where file.pathExtension == "jsonl" {
                        let id = file.deletingPathExtension().lastPathComponent
                        if wanted.contains(id) { files[id, default: []].append(file) }
                    }
                }
            }
            return files
        }
        // A resumed session can have API charges on a day with no JSONL usage.
        // Still require its transcript so request identity/snapshot overlap can
        // be checked before adding it to this day's otherwise empty CLI report.
        for sid in datedTelemetry.subtracting(originalIDs).sorted() where files[sid]?.count == 1 {
            result.sessions.append(.init(id: UsageSource.sessionID(agent: "claude", rawID: sid), models: [], usage: .zero,
                lastActivity: telemetryEvents[sid]?.compactMap(\.timestamp).max(), agent: "claude", originalID: sid))
        }
        let tariffKey = pricingKey ?? HexDigest.sha256(configuration)
        let executableStat = ClaudeAccountingMemo.FileStat.of(executable)
        var preparedTariff: ClaudeAccountingMemo.PreparedTariff?
        func currentTariff() -> ClaudeAccountingMemo.PreparedTariff {
            if let preparedTariff { return preparedTariff }
            let loaded = ClaudeAccountingMemo.shared.tariff(key: tariffKey, configuration: configuration)
            preparedTariff = loaded
            return loaded
        }

        var pendingCacheKeys: [Int: (key: ClaudeAccountingMemo.SessionKey, baseline: UsageSession)] = [:]
        var requests: [TranscriptRequest] = []
        var owners: [String: Int] = [:]
        var replacements = Set<Int>()
        var incomplete = Set<Int>()
        var missingCountersBySession: [Int: Int] = [:]
        func mark(_ index: Int, _ reason: UsageCostReason) {
            result.sessions[index].usage.costIsIncomplete = true
            let reasons = (result.sessions[index].costReasons ?? []) + [reason]
            result.sessions[index].costReasons = Array(Set(reasons)).sorted { $0.rawValue < $1.rawValue }
            incomplete.insert(index)
        }
        func finalizeDiagnostics() {
            for index in result.sessions.indices where result.sessions[index].sourceID == "claude" {
                let session = result.sessions[index]
                guard session.usage.costIsIncomplete == true else {
                    result.sessions[index].costDiagnostics = nil
                    continue
                }
                let reasons = session.costReasons ?? [.missingPrice]
                let unpricedParts = session.modelBreakdowns.filter { $0.usage.costIsIncomplete == true }
                let unpricedModels = Array(Set(unpricedParts.map(\.id).filter { !$0.isEmpty })).sorted()
                let unpricedTokens = unpricedParts.isEmpty ? session.usage.total : unpricedParts.reduce(Int64(0)) { $0 + $1.usage.total }
                let missingReqs = missingCountersBySession[index, default: 0]
                result.sessions[index].costDiagnostics = reasons.prefix(16).map { reason in
                    SessionCostDiagnostic(
                        sessionShortID: session.shortID,
                        sourceID: session.sourceID,
                        reason: reason,
                        models: reason == .missingPrice ? (unpricedModels.isEmpty ? session.models : unpricedModels) : session.models,
                        unpricedTokens: reason == .missingPrice ? max(0, unpricedTokens) : 0,
                        missingCounterRequests: reason == .countersMissing ? max(0, missingReqs) : 0,
                        countedCost: max(0, session.usage.cost)
                    )
                }
            }
        }
        for index in result.sessions.indices where result.sessions[index].sourceID == "claude" {
            try Task.checkCancellation()
            let session = result.sessions[index]
            if telemetryFailed { mark(index, .telemetryUnavailable) }
            guard let paths = files[session.rawID] else { continue }
            guard paths.count == 1 else { mark(index, .ambiguousSource); continue }
            let mainFile = paths[0]
            let subagents = Self.subagentFiles(of: mainFile)
            let events = telemetryEvents[session.rawID.lowercased()] ?? []
            if let executableStat {
                let allFiles = [mainFile] + subagents
                let fileStats = allFiles.compactMap(ClaudeAccountingMemo.FileStat.of)
                if fileStats.count == allFiles.count {
                    let cacheKey = ClaudeAccountingMemo.SessionKey(
                        dayKey: original.day.cacheKey,
                        sessionRawID: session.rawID,
                        files: fileStats,
                        executable: executableStat,
                        tariffKey: tariffKey,
                        telemetryFailed: telemetryFailed,
                        telemetryDigest: ClaudeAccountingMemo.telemetryDigest(events)
                    )
                    if let cached = ClaudeAccountingMemo.shared.lookup(cacheKey, baseline: session) {
                        cacheHits += 1
                        result.sessions[index] = cached
                        continue
                    }
                    cacheMisses += 1
                    pendingCacheKeys[index] = (cacheKey, session)
                } else {
                    cacheMisses += 1
                }
            } else {
                cacheMisses += 1
            }
            let parsed: SessionTranscript?
            let includeWhenComplete = !events.isEmpty
            do {
                parsed = try await Self.background {
                    try Self.read(mainFile, subagents: subagents, sessionID: session.rawID, includeWhenComplete: includeWhenComplete)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                switch error {
                case UsageError.outputTooLarge, TranscriptError.tooLarge: mark(index, .sourceTooLarge)
                default: mark(index, .sourceUnavailable)
                }
                continue
            }
            guard var transcript = parsed else {
                if let pending = pendingCacheKeys.removeValue(forKey: index) {
                    if incomplete.contains(index) { result.sessions[index].usage.costIsIncomplete = true }
                    finalizeDiagnostics()
                    ClaudeAccountingMemo.shared.store(pending.key, baseline: pending.baseline, reconciled: result.sessions[index])
                }
                continue
            }
            let sourceUncertain = transcript.usageIsUncertain(on: original.day)
            if sourceUncertain { mark(index, .sourceIncomplete) }
            let main = transcript.requests.filter { !$0.isSupplemental && !$0.isReplay && $0.belongs(to: original.day)
                && $0.billing.tokens["input_tokens"] != nil && $0.billing.tokens["output_tokens"] != nil }
            let observed = Dictionary(grouping: main, by: \.modelForAccounting).mapValues { $0.reduce(TokenUsage.zero) { $0 + $1.usage } }.filter { $0.value.total > 0 }
            let reported = Dictionary(grouping: session.modelBreakdowns, by: \.id).mapValues { $0.reduce(TokenUsage.zero) { $0 + $1.usage } }.filter { $0.value.total > 0 }
            guard Set(observed.keys) == Set(reported.keys), observed.allSatisfy({ name, value in
                guard let other = reported[name] else { return false }
                return TokenCategory.allCases.allSatisfy { value.value(for: $0) == other.value(for: $0) }
            }) else { mark(index, .sourceMismatch); continue }
            let rates = currentTariff().rates
            ClaudeSessionAccounting.resolveCacheTTL(&transcript, rates: rates)
            if !events.isEmpty {
                transcript = ClaudeTelemetryAccounting.recover(transcript, sessionID: session.rawID, events: events, day: original.day, rates: rates)
                replacements.insert(index)
            }
            ClaudeSessionAccounting.distributeRemainders(&transcript, timezone: original.day.timezone)
            if !sourceUncertain, transcript.usageIsUncertain(on: original.day) { mark(index, .telemetryAmbiguous) }
            let missingCount = transcript.unknownCounterCount(on: original.day)
            if missingCount > 0 {
                missingCountersBySession[index] = missingCount
                mark(index, .countersMissing)
            }
            for var request in transcript.requests where !request.isReplay && (replacements.contains(index) || request.isSupplemental) {
                if !request.belongs(to: original.day) {
                    if (request.accountingIntervalStart ?? .distantFuture) < original.day.end,
                       (request.accountingIntervalEnd ?? .distantPast) >= original.day.date {
                        mark(index, .dayBoundary)
                    }
                    continue
                }
                guard request.billing.tokens["input_tokens"] != nil, request.billing.tokens["output_tokens"] != nil else {
                    mark(index, .sourceIncomplete); continue
                }
                // Empty requests add nothing and the helper omits them.
                guard request.usage.total > 0 else { continue }
                request.id = "request-" + UUID().uuidString
                owners[request.id] = index
                requests.append(request)
            }
        }
        guard !requests.isEmpty else {
            for index in incomplete { result.sessions[index].usage.costIsIncomplete = true }
            finalizeDiagnostics()
            for (index, pending) in pendingCacheKeys {
                ClaudeAccountingMemo.shared.store(pending.key, baseline: pending.baseline, reconciled: result.sessions[index])
            }
            return result
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llmusage-accounting-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let tariff: Data
            if let cachedTariff = currentTariff().claudeTariff {
                tariff = cachedTariff
            } else {
                let configs = try TranscriptPricingArchive.configurations(configuration: configuration)
                tariff = try JSONSerialization.data(withJSONObject: configs["claude"] ?? [:], options: [.sortedKeys])
            }
            try TranscriptCostService.prepare(requests, source: "claude", root: root, configuration: tariff)
            var env = environment
            env["CLAUDE_CONFIG_DIR"] = root.path
            env["XDG_CACHE_HOME"] = root.appendingPathComponent("cache").path
            let output = try await runner.run(executable: executable, arguments: ["claude", "session", "--json", "--offline",
                "--mode", "calculate", "--timezone", "UTC", "--config", root.appendingPathComponent("ccusage.json").path], environment: env)
            let prices = try TranscriptCostService.decode(output.stdout, source: "claude")
            // Replacements are atomic per session. A missing helper result must
            // not erase the CLI baseline or publish half a recalculated session.
            let groups = Dictionary(grouping: requests, by: { owners[$0.id]! })
            var failed = Set<Int>()
            for (index, rows) in groups where replacements.contains(index) {
                guard rows.allSatisfy({ request in
                    guard let usage = prices[request.id] else { return false }
                    return TokenCategory.allCases.allSatisfy { usage.value(for: $0) == request.usage.value(for: $0) }
                }) else { failed.insert(index); mark(index, .calculationFailed); continue }
                result.sessions[index].usage = .zero
                result.sessions[index].costReasons?.removeAll { $0 == .missingPrice }
                result.sessions[index].modelBreakdowns = []
                result.sessions[index].models = []
            }
            var backgroundBySession: [Int: [SessionBackgroundAllocation]] = [:]
            for request in requests {
                guard let index = owners[request.id] else { continue }
                guard !failed.contains(index) else { continue }
                guard let usage = prices[request.id], TokenCategory.allCases.allSatisfy({ usage.value(for: $0) == request.usage.value(for: $0) }) else {
                    mark(index, .calculationFailed); continue
                }
                if usage.costIsIncomplete == true { mark(index, .missingPrice) }
                result.sessions[index].usage = result.sessions[index].usage + usage
                if let model = result.sessions[index].modelBreakdowns.firstIndex(where: { $0.id == request.modelForAccounting }) {
                    result.sessions[index].modelBreakdowns[model].usage = result.sessions[index].modelBreakdowns[model].usage + usage
                } else {
                    result.sessions[index].modelBreakdowns.append(.init(id: request.modelForAccounting, usage: usage))
                    if !result.sessions[index].models.contains(request.modelForAccounting) { result.sessions[index].models.append(request.modelForAccounting) }
                }
                if request.isSupplemental && (usage.total > 0 || usage.cost > 0) {
                    var list = backgroundBySession[index, default: []]
                    if let existingIdx = list.firstIndex(where: {
                        $0.model == request.modelForAccounting && $0.isDistributedAcrossDays == request.isDistributedSupplemental
                    }) {
                        list[existingIdx].tokens += usage.total
                        list[existingIdx].cost += usage.cost
                        if let s = request.supplementalSpanStart {
                            list[existingIdx].spanStart = list[existingIdx].spanStart.map { min($0, s) } ?? s
                        }
                        if let e = request.supplementalSpanEnd {
                            list[existingIdx].spanEnd = list[existingIdx].spanEnd.map { max($0, e) } ?? e
                        }
                    } else {
                        list.append(SessionBackgroundAllocation(
                            model: request.modelForAccounting,
                            tokens: usage.total,
                            cost: usage.cost,
                            isDistributedAcrossDays: request.isDistributedSupplemental,
                            spanStart: request.supplementalSpanStart,
                            spanEnd: request.supplementalSpanEnd
                        ))
                    }
                    backgroundBySession[index] = list
                }
            }
            for (index, allocations) in backgroundBySession where !failed.contains(index) {
                result.sessions[index].backgroundAllocations = Array(allocations.prefix(32))
            }
        } catch is CancellationError { throw CancellationError() }
        catch { for index in Set(owners.values) { mark(index, .calculationFailed) } }
        for index in incomplete { result.sessions[index].usage.costIsIncomplete = true }
        finalizeDiagnostics()
        for (index, pending) in pendingCacheKeys {
            ClaudeAccountingMemo.shared.store(pending.key, baseline: pending.baseline, reconciled: result.sessions[index])
        }
        return result
    }

    private static func background<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    /// Subagent transcripts of one Claude session, as the CLI and chat reader include them.
    static func subagentFiles(of main: URL) -> [URL] {
        let directory = main.deletingPathExtension().appendingPathComponent("subagents")
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" && files.count < 1_000 { files.append(url) }
        return files.sorted { $0.path < $1.path }
    }

    private static let retainedRootKeys: Set<String> = [
        "type", "timestamp", "created_at", "sessionId", "requestId", "clientRequestId", "client_request_id",
        "uuid", "parentUuid", "isSidechain", "isApiErrorMessage", "modelUsage", "role", "model", "usage"
    ]
    private static let retainedMessageKeys: Set<String> = ["id", "role", "model", "usage", "stop_reason"]
    private static let retainedBlockKeys: Set<String> = ["type", "id", "tool_use_id"]

    private static func estimatedJSONBytes(_ value: Any, depth: Int = 0) -> Int {
        guard depth <= 16 else { return 64 }
        switch value {
        case let str as String:
            return str.utf8.count + 2
        case let dict as [String: Any]:
            var sum = 2
            for (k, v) in dict { sum += k.utf8.count + 4 + estimatedJSONBytes(v, depth: depth + 1) }
            return sum
        case let arr as [Any]:
            var sum = 2
            for item in arr { sum += estimatedJSONBytes(item, depth: depth + 1) + 1 }
            return sum
        case is NSNull:
            return 4
        default:
            return 16
        }
    }

    /// Read bounded chunks and retain accounting fields only. Large message/tool
    /// bodies must not impose the old 32 MiB whole-file limit on daily accounting.
    static func read(_ file: URL, subagents: [URL] = [], sessionID: String, includeWhenComplete: Bool = false) throws -> SessionTranscript? {
        let maximumBytes = TranscriptService.maximumBytes
        var readBytes = 0, retainedBytes = 0
        var events: [TranscriptEvent] = []
        var hasSnapshot = false, hasForeignSnapshot = false, hasPlaceholder = false, hasInvalidLine = false
        var origin = file.path
        func consume(_ line: Data) throws {
            try Task.checkCancellation()
            guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
            let outcome: Result<[String: Any]?, Error> = autoreleasepool {
                do {
                    guard let root = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                        return .success(nil)
                    }
                    var acceptModelUsage = true
                    if root["modelUsage"] != nil {
                        if root["sessionId"] as? String == sessionID {
                            hasSnapshot = true
                        } else {
                            // Forked sessions retain parent cost-state rows under the
                            // parent sessionId. Reject those totals without aborting
                            // transcript/telemetry reconciliation for this session.
                            hasForeignSnapshot = true
                            acceptModelUsage = false
                        }
                    }
                    var row: [String: Any] = [:]
                    row.reserveCapacity(min(root.count, Self.retainedRootKeys.count + 2))
                    for (key, value) in root where Self.retainedRootKeys.contains(key) && (acceptModelUsage || key != "modelUsage") {
                        row[key] = value
                    }
                    if let attachment = root["attachment"] as? [String: Any], let attachType = attachment["type"] {
                        row["attachment"] = ["type": attachType]
                    }
                    if let message = root["message"] as? [String: Any] {
                        var safe: [String: Any] = [:]
                        safe.reserveCapacity(6)
                        for (key, value) in message where Self.retainedMessageKeys.contains(key) {
                            safe[key] = value
                        }
                        if let usage = message["usage"] as? [String: Any],
                           TranscriptUsageParser.isPlaceholder(usage, message: message) {
                            hasPlaceholder = true
                        }
                        if let blocks = message["content"] as? [[String: Any]] {
                            safe["content"] = blocks.map { block in
                                var filtered: [String: Any] = [:]
                                for (k, v) in block where Self.retainedBlockKeys.contains(k) { filtered[k] = v }
                                return filtered
                            }
                        }
                        row["message"] = safe
                    }
                    return .success(row)
                } catch {
                    return .failure(error)
                }
            }
            let row: [String: Any]
            switch outcome {
            case .success(let parsed):
                guard let parsed else {
                    if includeWhenComplete { hasInvalidLine = true }
                    return
                }
                row = parsed
            case .failure(let error):
                if includeWhenComplete, !(error is UsageError) {
                    hasInvalidLine = true
                    return
                }
                throw error
            }
            retainedBytes += Self.estimatedJSONBytes(row)
            guard retainedBytes <= 32 * 1024 * 1024, events.count < 200_000 else { throw UsageError.outputTooLarge }
            let record = TranscriptRecord(object: row, prettyPrinted: false, sequence: events.count, origin: origin)
            var event = TranscriptEvent(id: "accounting-\(events.count)", kind: .context, title: "")
            event.attach(record)
            events.append(event)
        }
        for url in [file] + subagents {
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, readBytes + size <= maximumBytes else { throw UsageError.outputTooLarge }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            origin = url.path
            var pending = Data()
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                readBytes += chunk.count
                guard readBytes <= maximumBytes else { throw UsageError.outputTooLarge }
                pending.append(chunk)
                var start = pending.startIndex
                while let newline = pending[start...].firstIndex(of: 10) {
                    guard newline - start <= 16 * 1024 * 1024 else { throw UsageError.outputTooLarge }
                    try consume(Data(pending[start..<newline]))
                    start = newline + 1
                }
                pending = Data(pending[start...])
                guard pending.count <= 16 * 1024 * 1024 else { throw UsageError.outputTooLarge }
            }
            if !pending.isEmpty { try consume(pending) }
        }
        if includeWhenComplete {
            guard !events.isEmpty || hasInvalidLine else {
                throw TranscriptError.unavailable("Empty transcript")
            }
        } else {
            // Without a total or a placeholder the CLI baseline is already complete.
            guard hasSnapshot || hasForeignSnapshot || hasPlaceholder else { return nil }
        }
        if hasForeignSnapshot {
            // Do not apply post-fork cumulative totals against pre-fork messages.
            events = events.map { event in
                var copy = event
                copy.records = event.records.map { record in
                    var obj = record.parsedObject
                    guard obj.removeValue(forKey: "modelUsage") != nil else { return record }
                    return TranscriptRecord(object: obj, prettyPrinted: false, sequence: record.sequence, origin: record.origin)
                }
                return copy
            }
        }
        var annotated = try TranscriptUsageParser.annotate(.init(events: events, usageUncertain: hasInvalidLine || hasForeignSnapshot, usageHasUnscopedUncertainty: hasInvalidLine || hasForeignSnapshot), source: "claude")
        annotated.claudeSessionID = ClaudeTelemetrySanitizer.session(sessionID)
        return annotated
    }
}
