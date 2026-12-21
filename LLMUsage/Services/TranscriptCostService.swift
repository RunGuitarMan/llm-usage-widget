import Foundation
import CryptoKit

private final class PricingArchiveMemo: @unchecked Sendable {
    struct LookupKey: Hashable {
        var directory: String
        var configuration: Data
        var customPricingFingerprint: String
        var codexTier: String
        var engineID: String?
    }
    struct Entry {
        var key: String
        var byteCount: Int
    }
    private let lock = NSLock()
    private var entries: [LookupKey: Entry] = [:]

    func get(_ key: LookupKey) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    func set(_ key: LookupKey, entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        if entries.count >= 32 { entries.removeAll(keepingCapacity: true) }
        entries[key] = entry
    }
}

/// Only tariff options are archived. Source paths, credentials and arbitrary
/// CLI options never travel into an isolated per-request calculation.
struct TranscriptPricingArchive: Sendable {
    private static let memo = PricingArchiveMemo()
    private static let maximumRetainedReceipts = 16

    var directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LLMUsage/Pricing/Reports", isDirectory: true)

    func save(
        configuration: Data,
        customPricing: CustomPricingPolicy = .default,
        catalogPrices: ClaudePricingOverrides = [:],
        environment: [String: String] = [:],
        engineID: String? = nil
    ) throws -> String {
        let codexTier = Self.codexFallbackTier(environment: environment)
        let customFingerprint = customPricing.fingerprint ?? "default"
        let lookup = PricingArchiveMemo.LookupKey(
            directory: directory.path,
            configuration: configuration,
            customPricingFingerprint: customFingerprint,
            codexTier: codexTier,
            engineID: engineID
        )
        if let cached = Self.memo.get(lookup) {
            let existing = directory.appendingPathComponent(cached.key + ".json")
            if (try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize) == cached.byteCount {
                return cached.key
            }
        }
        var archive = try Self.configurations(configuration: configuration, environment: environment)
        archive["_engineID"] = engineID
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let customData = try? encoder.encode(customPricing),
           let customJSON = try? JSONSerialization.jsonObject(with: customData) {
            archive["_customPricing"] = customJSON
        }
        if !catalogPrices.isEmpty {
            archive["_catalogPrices"] = catalogPrices
        }
        let data = try JSONSerialization.data(withJSONObject: archive, options: [.sortedKeys])
        let key = HexDigest.sha256(data)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(key + ".json")
        // Existence alone cannot guarantee that a content-addressed receipt is intact.
        var wroteNewFile = false
        if (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) != data.count
            || (try? Data(contentsOf: file)) != data {
            try data.write(to: file, options: .atomic)
            wroteNewFile = true
        }
        Self.memo.set(lookup, entry: .init(key: key, byteCount: data.count))
        if wroteNewFile {
            Self.pruneOldReceipts(in: directory, keeping: key)
        }
        return key
    }

    private static func pruneOldReceipts(in directory: URL, keeping activeKey: String) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        ) else { return }
        let receipts = urls.filter {
            $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent != activeKey
                && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
        }
        guard receipts.count >= maximumRetainedReceipts else { return }
        let ordered = receipts.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }
        for stale in ordered.dropFirst(maximumRetainedReceipts - 1) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    static func configurations(configuration: Data, environment: [String: String] = [:]) throws -> [String: Any] {
        let root = try JSONSerialization.jsonObject(with: configuration) as? [String: Any] ?? [:]
        var archive: [String: Any] = [:]
        for source in TranscriptUsageParser.supportedSources {
            var maps = [TranscriptJSON.object(root["defaults"])]
            let commands = TranscriptJSON.object(root["commands"])
            if source == "claude" {
                maps += [TranscriptJSON.object(commands["claude session"]), TranscriptJSON.object(commands["session"]),
                         TranscriptJSON.object(commands["claude:session"])]
                let claude = TranscriptJSON.object(root["claude"])
                maps += [TranscriptJSON.object(claude["defaults"]), TranscriptJSON.object(TranscriptJSON.object(claude["commands"])["session"])]
            } else { maps.append(TranscriptJSON.object(commands["session"])) }
            var overrides: [String: [String: Any]] = [:]
            var options: [String: Any] = [:]
            for map in maps {
                for (model, value) in TranscriptJSON.object(map["pricingOverrides"]) {
                    overrides[model] = (overrides[model] ?? [:]).merging(TranscriptJSON.object(value)) { _, new in new }
                }
                if let speed = map["speed"] as? String, ["auto", "standard", "fast"].contains(speed) { options["speed"] = speed }
            }
            options["pricingOverrides"] = overrides
            var config: [String: Any] = ["defaults": options]
            if source == "codex" { config["llmUsageFallbackTier"] = Self.codexFallbackTier(environment: environment) }
            archive[source] = config
        }
        return archive
    }

    static func codexFallbackTier(environment: [String: String]) -> String {
        guard !environment.isEmpty else { return "standard" }
        let home = URL(fileURLWithPath: environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path)
        for root in TranscriptService(home: home, environment: environment).roots(for: "codex") {
            let file = root.appendingPathComponent("config.toml")
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
                  let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            // Deliberately mirror ccusage 20.0.26 speed.rs, including its line-based
            // lookup. Do not copy the user's configuration into the pricing sandbox.
            for line in content.split(separator: "\n") {
                let setting = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                let parts = setting.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "service_tier" else { continue }
                let tier = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if ["fast", "priority"].contains(tier) { return "fast" }
            }
        }
        return "standard"
    }

    func configuration(key: String, source: String, expectedEngineID: String? = nil) throws -> Data {
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw URLError(.cannotParseResponse) }
        let file = directory.appendingPathComponent(key + ".json")
        guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= ClaudePricingCache.maximumBytes else { throw UsageError.outputTooLarge }
        let data = try Data(contentsOf: file)
        guard HexDigest.sha256(data) == key,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let config = root[source] else { throw URLError(.cannotParseResponse) }
        if let expectedEngineID, root["_engineID"] as? String != expectedEngineID {
            throw UsageError.runtimeUnavailable
        }
        return try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
    }

    func customPricingContext(
        key: String,
        expectedEngineID: String? = nil
    ) throws -> (customPricing: CustomPricingPolicy, catalogPrices: ClaudePricingOverrides) {
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw URLError(.cannotParseResponse) }
        let file = directory.appendingPathComponent(key + ".json")
        guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= ClaudePricingCache.maximumBytes else { throw UsageError.outputTooLarge }
        let data = try Data(contentsOf: file)
        guard HexDigest.sha256(data) == key,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        if let expectedEngineID, root["_engineID"] as? String != expectedEngineID {
            throw UsageError.runtimeUnavailable
        }
        var policy: CustomPricingPolicy = .default
        if let rawPolicy = root["_customPricing"],
           let policyData = try? JSONSerialization.data(withJSONObject: rawPolicy),
           let decoded = try? JSONDecoder().decode(CustomPricingPolicy.self, from: policyData) {
            policy = decoded
        }
        var catalog: ClaudePricingOverrides = [:]
        if let rawCatalog = root["_catalogPrices"] as? [String: [String: Double]] {
            catalog = rawCatalog
        } else if let nessy = root["nessy"] as? [String: Any],
                  let defaults = nessy["defaults"] as? [String: Any],
                  let overrides = defaults["pricingOverrides"] as? [String: [String: Double]] {
            catalog = overrides
        }
        return (policy, catalog)
    }
}

struct TranscriptCostService: Sendable {
    var runtime: CCUsageRuntime? = .shared
    var archive = TranscriptPricingArchive()
    var resolver = CCUsageExecutableResolver()
    var runner = ProcessRunner(timeout: 90)
    var telemetryStore: ClaudeTelemetryStore?
    var customPricing: CustomPricingPolicy? = nil

    func price(_ original: SessionTranscript, source: String, customPath: String, pricingKey: String?,
               timezone: String = "UTC", distributeMultiDayRemainders: Bool = true) async throws -> SessionTranscript {
        guard original.usageSupported, !original.requests.isEmpty || (source == "claude" && original.claudeSessionID != nil) else { return original }
        if source == "nessy" {
            return try await priceNessy(original, pricingKey: pricingKey)
        }
        if let runtime {
            return try await runtime.withExecutable { executable in
                try await price(original, source: source, pricingKey: pricingKey, executable: executable,
                                timezone: timezone, distributeMultiDayRemainders: distributeMultiDayRemainders)
            }
        }
        return try await price(original, source: source, pricingKey: pricingKey,
                               executable: try await resolver.resolve(customPath: customPath),
                               timezone: timezone, distributeMultiDayRemainders: distributeMultiDayRemainders)
    }

    private func priceNessy(_ original: SessionTranscript, pricingKey: String?) async throws -> SessionTranscript {
        var transcript = original
        let expectedEngine = runtime == nil ? nil : CCUsageManifest.bundled?.engineID
        let policy: CustomPricingPolicy
        let catalogPrices: ClaudePricingOverrides
        if let pricingKey, let saved = try? archive.customPricingContext(key: pricingKey, expectedEngineID: expectedEngine) {
            policy = saved.customPricing
            catalogPrices = saved.catalogPrices
        } else {
            policy = customPricing ?? UsageStore.loadCustomPricingPolicy(from: .standard)
            catalogPrices = (try? await ClaudePricingCache.sharedTranscript.refresh()) ?? [:]
            if pricingKey != nil {
                transcript.usageUncertain = true
                transcript.notices.append(L10n.text("Версия расчёта или тарифы исходного отчёта отличаются. Стоимость пересчитана; обновите статистику для сверки."))
            }
        }
        for index in transcript.requests.indices where !transcript.requests[index].isReplay {
            let request = transcript.requests[index]
            if request.usage.total == 0 {
                transcript.requests[index].usage = .init(costIsIncomplete: false)
                transcript.requests[index].priced = true
                continue
            }
            transcript.requests[index].usage = NessyUsageService.price(
                model: request.model,
                usage: request.usage,
                customPricing: policy,
                catalogPrices: catalogPrices
            )
            transcript.requests[index].priced = true
        }
        transcript.id = UUID()
        return transcript
    }
    private func price(_ original: SessionTranscript, source: String, pricingKey: String?, executable: URL,
                       timezone: String, distributeMultiDayRemainders: Bool) async throws -> SessionTranscript {
        var transcript = original
        var telemetry: (sid: String, events: [ClaudeTelemetryEvent])?
        if source == "claude", !transcript.imported, let sid = transcript.claudeSessionID,
           let store = telemetryStore ?? (runtime == nil ? nil : .shared) {
            do {
                let events = try await store.events(sessionID: sid)
                telemetry = (sid, events)
            }
            catch is CancellationError { throw CancellationError() }
            catch { transcript.usageUncertain = true }
        }
        guard !transcript.requests.isEmpty || telemetry?.events.isEmpty == false else { return transcript }
        let configuration: Data
        let activeCustomPricing: CustomPricingPolicy
        let expectedEngine = runtime == nil ? nil : CCUsageManifest.bundled?.engineID
        if let pricingKey, let saved = try? archive.configuration(key: pricingKey, source: source, expectedEngineID: expectedEngine) {
            activeCustomPricing = (try? archive.customPricingContext(key: pricingKey, expectedEngineID: expectedEngine).customPricing)
                ?? customPricing ?? UsageStore.loadCustomPricingPolicy(from: .standard)
            configuration = Self.injectingCustomPricing(into: saved, customPricing: activeCustomPricing, requests: transcript.requests)
        } else {
            // Old snapshots have no tariff receipt. They remain readable, but a
            // calculation at today's rates cannot claim to verify an old report.
            activeCustomPricing = customPricing ?? UsageStore.loadCustomPricingPolicy(from: .standard)
            let prices = try await ClaudePricingCache.sharedTranscript.refresh()
            let env = runtime == nil ? ProcessRunner.environment(for: executable) : CCUsageRuntime.environment()
            let config = try CCUsagePricingConfiguration.contents(
                prices: prices,
                customPricing: activeCustomPricing,
                candidateModels: Set(transcript.requests.map(\.model)),
                environment: env
            )
            let key = try archive.save(
                configuration: config,
                customPricing: activeCustomPricing,
                catalogPrices: prices,
                environment: env,
                engineID: expectedEngine
            )
            let saved = try archive.configuration(key: key, source: source)
            configuration = Self.injectingCustomPricing(into: saved, customPricing: activeCustomPricing, requests: transcript.requests)
            transcript.usageUncertain = true
            transcript.notices.append(L10n.text("Версия расчёта или тарифы исходного отчёта отличаются. Стоимость пересчитана; обновите статистику для сверки."))
        }
        if let root = try? JSONSerialization.jsonObject(with: configuration) as? [String: Any],
           let speed = (root["defaults"] as? [String: Any])?["speed"] as? String, ["auto", "standard", "fast"].contains(speed) {
            transcript.telemetryPricingSpeed = speed
        }
        transcript.telemetryRates = ClaudeTelemetryReconciler.rates(configuration)
        if source == "claude" {
            // Both recoveries solve cache-write TTLs from Claude's own costs at the report's tariffs.
            ClaudeSessionAccounting.resolveCacheTTL(&transcript, rates: transcript.telemetryRates)
            if let telemetry {
                transcript = ClaudeTelemetryAccounting.recover(transcript, sessionID: telemetry.sid, events: telemetry.events,
                                                               rates: transcript.telemetryRates, timezone: timezone)
            }
            if distributeMultiDayRemainders {
                ClaudeSessionAccounting.distributeRemainders(&transcript, timezone: timezone)
            }
        }
        guard !transcript.requests.isEmpty else { return transcript }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llmusage-chat-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A request without tokens costs nothing, and the helper omits empty
        // sessions. A placeholder still unexplained stays visibly unpriced.
        for index in transcript.requests.indices where !transcript.requests[index].isReplay && transcript.requests[index].usage.total == 0 {
            let request = transcript.requests[index]
            guard !request.countersUnknown || request.snapshotCovered else { continue }
            transcript.requests[index].usage = .init(costIsIncomplete: false)
            transcript.requests[index].priced = true
        }
        let requests = transcript.requests.filter { !$0.isReplay && !$0.model.isEmpty && $0.usage.total > 0 }
        guard requests.count <= TranscriptUsageParser.maximumRequests else { throw UsageError.outputTooLarge }
        let preparation = Task.detached(priority: .userInitiated) {
            try Self.prepare(requests, source: source, root: root, configuration: configuration)
        }
        try await withTaskCancellationHandler(operation: { try await preparation.value }, onCancel: { preparation.cancel() })
        try Task.checkCancellation()
        var environment = (runtime == nil ? ProcessRunner.environment(for: executable) : CCUsageRuntime.environment())
        environment[TranscriptSource.all[source]!.variable] = root.path
        environment["XDG_CACHE_HOME"] = root.appendingPathComponent("cache").path
        var arguments = [source, "session", "--json", "--offline", "--timezone", "UTC", "--config", root.appendingPathComponent("ccusage.json").path]
        if source != "codex" { arguments += ["--mode", "calculate"] }
        let output = try await runner.run(executable: executable, arguments: arguments, environment: environment)
        let prices = try Self.decode(output.stdout, source: source)
        for index in transcript.requests.indices {
            guard let usage = prices[transcript.requests[index].id] else { continue }
            transcript.requests[index].usage = usage
            transcript.requests[index].priced = true
        }
        transcript.id = UUID()
        return transcript
    }

    private static func injectingCustomPricing(
        into configuration: Data,
        customPricing: CustomPricingPolicy,
        requests: [TranscriptRequest]
    ) -> Data {
        let candidates = Set(requests.map(\.model).filter { !$0.isEmpty })
        let extra = customPricing.overridesMap(for: candidates)
        guard !extra.isEmpty,
              var root = (try? JSONSerialization.jsonObject(with: configuration)) as? [String: Any] else {
            return configuration
        }
        var defaults = root["defaults"] as? [String: Any] ?? [:]
        var overrides = defaults["pricingOverrides"] as? [String: Any] ?? [:]
        for (model, rates) in extra {
            if overrides[model] != nil && customPricing.tariff(for: model)?.isUserModified != true {
                continue
            }
            let existing = overrides[model] as? [String: Any] ?? [:]
            overrides[model] = existing.merging(rates as [String: Any]) { _, custom in custom }
        }
        defaults["pricingOverrides"] = overrides
        root["defaults"] = defaults
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? configuration
    }

    static func prepare(_ requests: [TranscriptRequest], source: String, root: URL, configuration: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try configuration.write(to: root.appendingPathComponent("ccusage.json"), options: .atomic)
        if source == "codex" {
            let config = try JSONSerialization.jsonObject(with: configuration) as? [String: Any] ?? [:]
            let tier = config["llmUsageFallbackTier"] as? String == "fast" ? "fast" : "standard"
            try Data("service_tier = \"\(tier)\"\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        }
        let directory = root.appendingPathComponent(source == "claude" ? "projects/chat" : source == "codex" ? "sessions" : "chats")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for request in requests {
            try Task.checkCancellation()
            let date = formatter.string(from: request.timestamp ?? Date(timeIntervalSince1970: 0))
            let rows: [[String: Any]]
            if source == "claude" {
                var usage = request.billing.tokens.mapValues { $0 as Any }
                if let speed = request.billing.speed { usage["speed"] = speed }
                if !request.billing.cacheCreation.isEmpty { usage["cache_creation"] = request.billing.cacheCreation }
                rows = [["type": "assistant", "timestamp": date, "sessionId": request.id, "requestId": request.id,
                         "message": ["id": request.id, "model": request.model, "role": "assistant", "usage": usage]]]
            } else if source == "codex" {
                var context: [String: Any] = ["model": request.model]
                if let speed = request.billing.speed { context["service_tier"] = speed }
                var tokens = request.billing.tokens
                tokens["cache_write_input_tokens"] = tokens.removeValue(forKey: "cache_creation_tokens")
                rows = [["type": "session_meta", "timestamp": date, "payload": ["id": request.id]],
                        ["type": "turn_context", "timestamp": date, "payload": context],
                        ["type": "event_msg", "timestamp": date, "payload": ["type": "thread_settings_applied", "thread_settings": context]],
                        ["type": "event_msg", "timestamp": date, "payload": ["type": "token_count", "info": ["last_token_usage": tokens]]]]
            } else {
                rows = [["sessionId": request.id, "messages": [["type": "gemini", "id": request.id, "timestamp": date,
                         "model": request.model, "tokens": request.billing.tokens]]]]
            }
            let contents = try rows.reduce(into: Data()) { result, row in
                result += try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); result.append(10)
            }
            try contents.write(to: directory.appendingPathComponent(request.id + (source == "gemini" ? ".json" : ".jsonl")))
        }
    }

    static func decode(_ data: Data, source: String) throws -> [String: TokenUsage] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["sessions"] as? [[String: Any]] else { throw UsageError.malformedJSON("Missing per-request sessions") }
        var result: [String: TokenUsage] = [:]
        for row in rows {
            guard let rawID = row["sessionId"] as? String else { throw UsageError.malformedJSON("Missing request identity") }
            let id = URL(fileURLWithPath: rawID).deletingPathExtension().lastPathComponent
            guard id.hasPrefix("request-"), result[id] == nil else { throw UsageError.malformedJSON("Unexpected request identity") }
            func tokens(_ key: String) throws -> Int64 {
                guard let value = row[key] else { return 0 }
                guard let value = TranscriptUsageParser.number(value) else { throw UsageError.malformedJSON("Invalid request tokens") }
                return value
            }
            let input = try tokens("inputTokens"), output = try tokens("outputTokens")
            let create = try tokens("cacheCreationTokens"), read = try tokens("cacheReadTokens")
            let total = try tokens("totalTokens")
            guard total >= input + output + create + read else { throw UsageError.malformedJSON("Invalid request total") }
            let amount = (row["totalCost"] ?? row["costUSD"]) as? Double
            if let amount, !amount.isFinite || amount < 0 || amount > 1e12 { throw UsageError.malformedJSON("Invalid request cost") }
            let breakdown = row["modelBreakdowns"] as? [[String: Any]] ?? Array((row["models"] as? [String: [String: Any]] ?? [:]).values)
            let missing = amount == nil || breakdown.contains { $0["missingPricing"] as? Bool == true }
            result[id] = .init(input: input, output: output, cacheCreate: create, cacheRead: read, cost: amount ?? 0,
                              additional: total - input - output - create - read, costIsIncomplete: missing)
        }
        return result
    }
}
