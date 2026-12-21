import Foundation
#if SWIFT_PACKAGE
@testable import LLMUsageCore
#elseif !PORTABLE_CHECKS
@testable import LLMUsage
#endif

struct EmptyPricingFixture: ClaudePricingProviding {
    func refresh() async throws -> ClaudePricingOverrides { [:] }
}

private struct PricingFailure: Error, CustomStringConvertible { var description: String }
private func requirePricing(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw PricingFailure(description: message) }
}

private actor PricingServer {
    var replies: [PricingResponse]
    var etags: [String?] = []
    init(_ replies: [PricingResponse]) { self.replies = replies }
    nonisolated var fetch: ClaudePricingCache.Fetch { { try await self.respond($0) } }
    func respond(_ etag: String?) throws -> PricingResponse {
        etags.append(etag)
        guard !replies.isEmpty else { throw URLError(.notConnectedToInternet) }
        return replies.removeFirst()
    }
}

enum PricingScenarios {
    static let model = "claude-pricing-fixture-999"
    static let catalog = Data(#"{"claude-pricing-fixture-999":{"input_cost_per_token":0.000002,"output_cost_per_token":0.00001,"cache_creation_input_token_cost":0.0000025,"cache_read_input_token_cost":0.0000002,"input_cost_per_token_above_200k_tokens":0.000004,"output_cost_per_token_above_200k_tokens":0.00002,"cache_creation_input_token_cost_above_200k_tokens":0.000005,"cache_read_input_token_cost_above_200k_tokens":0.0000004,"provider_specific_entry":{"fast":2},"max_input_tokens":1000000},"gpt-fixture":{"input_cost_per_token":1,"output_cost_per_token":2}}"#.utf8)
    static func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LLM Usage Pricing \(UUID().uuidString)")
    }

    @MainActor static func run(check: (String, () async throws -> Void) async -> Void) async {
        await check("Pricing: unwritable cache retains fetched rates in memory and recovers on revalidation") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            // A regular file in place of the cache directory fails regardless of test-user privileges.
            try Data("blocked".utf8).write(to: directory)
            let server = PricingServer([.init(status: 200, data: catalog, etag: "v1"),
                .init(status: 304, data: Data(), etag: nil)])
            let cache = ClaudePricingCache(directory: directory, fetch: server.fetch)
            let fresh = try await cache.refresh()
            try FileManager.default.removeItem(at: directory)
            let revalidated = try await cache.refresh()
            let offline = try await cache.refresh()
            let restarted = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(!fresh.isEmpty && fresh == revalidated && fresh == offline && fresh == restarted,
                               "An optional disk cache failure lost usable prices or prevented recovery")
        }
        await check("Pricing: failed 304 persistence preserves previously loaded prices") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let server = PricingServer([.init(status: 200, data: catalog, etag: "v1"),
                .init(status: 304, data: Data(), etag: nil)])
            let cache = ClaudePricingCache(directory: directory, fetch: server.fetch)
            let fresh = try await cache.refresh()
            let file = directory.appendingPathComponent(ClaudePricingCache.filename)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            let revalidated = try await cache.refresh()
            let offline = try await cache.refresh()
            try requirePricing(fresh == revalidated && fresh == offline, "A failed metadata write aborted usable pricing")
        }
        await check("Pricing: persisted Claude rates survive restart and a network failure") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let server = PricingServer([.init(status: 200, data: catalog, etag: "v1")])
            let online = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            let offline = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(online == offline && online.count == 1, "Restart lost prices or changed other providers")
            try requirePricing(offline[model]?["cacheReadInputTokenCostAbove200kTokens"] == 0.0000004
                && offline[model]?["fastMultiplier"] == 2, "A rate component was dropped")
            let requests = await server.etags
            try requirePricing(requests.count == 2 && requests[0] == nil && requests[1] == "v1", "ETag not persisted")
        }
        await check("Pricing: each refresh revalidates and newer prices replace cached values") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let updated = Data(#"{"claude-pricing-fixture-999":{"input_cost_per_token":0.000003,"output_cost_per_token":0.00002}}"#.utf8)
            let server = PricingServer([.init(status: 200, data: catalog, etag: "v1"),
                .init(status: 304, data: Data(), etag: nil), .init(status: 200, data: updated, etag: "v2")])
            let cache = ClaudePricingCache(directory: directory, fetch: server.fetch)
            let first = try await cache.refresh()
            let revalidated = try await cache.refresh()
            let second = try await cache.refresh()
            let reopened = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(first == revalidated && second == reopened && first != second, "Prices did not refresh/revalidate")
            try requirePricing(second[model]?["inputCostPerToken"] == 0.000003
                && second[model]?["cacheCreationInputTokenCost"] == 0.000003 * 1.25, "New tariff or defaults were lost")
            let requests = await server.etags
            try requirePricing(requests == [nil, "v1", "v1", "v2"], "Refresh skipped the network or reused the wrong validator")
        }
        await check("Pricing: HTTP errors and malformed rates never overwrite a good cache") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let invalidBodies = ["<html>unavailable</html>", "{}", "null",
                #"{"claude-pricing-fixture-999":{"input_cost_per_token":true,"output_cost_per_token":1}}"#,
                #"{"claude-pricing-fixture-999":{"input_cost_per_token":-1,"output_cost_per_token":1}}"#,
                #"{"claude-pricing-fixture-999":{"input_cost_per_token":1,"output_cost_per_token":1,"max_input_tokens":1.5}}"#]
            let replies = [.init(status: 200, data: catalog, etag: "good")] as [PricingResponse]
            let server = PricingServer(replies + invalidBodies.map { .init(status: 200, data: Data($0.utf8), etag: "bad") }
                + [.init(status: 503, data: catalog, etag: "bad")])
            let cache = ClaudePricingCache(directory: directory, fetch: server.fetch)
            let good = try await cache.refresh()
            for _ in 0...invalidBodies.count {
                let current = try await cache.refresh()
                try requirePricing(current == good, "Invalid refresh destroyed the cached tariff")
            }
            let persisted = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(persisted == good, "Invalid response was persisted")
        }
        await check("Pricing: first offline launch and corrupt cache safely use CLI fallback") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let server = PricingServer([])
            let empty = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(empty.isEmpty, "Invented prices without a cache")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("broken".utf8).write(to: directory.appendingPathComponent(ClaudePricingCache.filename))
            let corrupt = try await ClaudePricingCache(directory: directory, fetch: server.fetch).refresh()
            try requirePricing(corrupt.isEmpty, "Corrupt cache was trusted")
            let recovery = PricingServer([.init(status: 200, data: catalog, etag: nil)])
            let recovered = try await ClaudePricingCache(directory: directory, fetch: recovery.fetch).refresh()
            try requirePricing(!recovered.isEmpty, "Corrupt cache could not recover")
        }
        await check("Pricing: disappeared models retain their last valid rates") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let newer = Data(#"{"claude-another-fixture":{"input_cost_per_token":0,"output_cost_per_token":0}}"#.utf8)
            let server = PricingServer([.init(status: 200, data: catalog, etag: nil), .init(status: 200, data: newer, etag: nil)])
            let cache = ClaudePricingCache(directory: directory, fetch: server.fetch)
            let first = try await cache.refresh()
            let second = try await cache.refresh()
            try requirePricing(second[model] == first[model] && second["claude-another-fixture"]?["inputCostPerToken"] == 0,
                               "A removed model vanished or a legitimate zero price was rejected")
        }
        await check("Pricing: concurrent reports share one atomic refresh") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let server = PricingServer([.init(status: 200, data: catalog, etag: "v1")])
            let cache = ClaudePricingCache(directory: directory) { etag in
                try await Task.sleep(nanoseconds: 50_000_000)
                return try await server.respond(etag)
            }
            async let first = cache.refresh()
            async let second = cache.refresh()
            let values = try await (first, second)
            let requests = await server.etags
            try requirePricing(values.0 == values.1 && !values.0.isEmpty && requests.count == 1,
                               "Concurrent reports raced or fetched different prices")
        }
        await check("Pricing: generated config preserves user overrides, source options and stores") {
            let directory = directory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let user = directory.appendingPathComponent("custom claude")
            try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
            let original = Data(#"{"defaults":{"timezone":"Europe/Moscow","pricingOverrides":{"claude-pricing-fixture-999":{"inputCostPerToken":0.5},"private":{"outputCostPerToken":0.9}}},"claude":{"commands":{"session":{"pricingOverrides":{"claude-pricing-fixture-999":{"outputCostPerToken":0.7}}}}},"pi":{"stores":[{"name":"omp","path":"/fixture"}]}}"#.utf8)
            let file = user.appendingPathComponent("ccusage.json")
            try original.write(to: file)
            let data = try CCUsagePricingConfiguration.contents(prices: ClaudePricingCache.parse(catalog),
                environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": " /missing, \(user.path) "], workingDirectory: directory)
            let root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let defaults = root["defaults"] as! [String: Any]
            let overrides = defaults["pricingOverrides"] as! [String: [String: Double]]
            try requirePricing(overrides[model]?["inputCostPerToken"] == 0.5
                && overrides[model]?["outputCostPerToken"] == 0.00001
                && overrides["private"]?["outputCostPerToken"] == 0.9, "User tariffs were replaced")
            try requirePricing(root["claude"] != nil && root["pi"] != nil && defaults["timezone"] as? String == "Europe/Moscow",
                               "Config lost source options or named stores")
            let unchanged = try Data(contentsOf: file)
            try requirePricing(unchanged == original, "User configuration was modified")
            let local = directory.appendingPathComponent(".ccusage")
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            try Data(#"{"defaults":{"timezone":"UTC"}}"#.utf8).write(to: local.appendingPathComponent("ccusage.json"))
            let localData = try CCUsagePricingConfiguration.contents(prices: [:], environment: ["CLAUDE_CONFIG_DIR": user.path], workingDirectory: directory)
            let localRoot = try JSONSerialization.jsonObject(with: localData) as! [String: Any]
            try requirePricing((localRoot["defaults"] as? [String: Any])?["timezone"] as? String == "UTC" && localRoot["pi"] == nil,
                               "Config precedence differs from ccusage")
        }
        await check("Pricing: default tgpt* rule makes all tgpt models free ($0) while Claude and other models keep standard pricing") {
            let policy = CustomPricingPolicy.default
            for freeModel in [
                "tgpt/qwen35-397b-a17b-fp8",
                "tgpt/qwen36-35b-a3b-fp8",
                "tgpt/deepseek-v4-flash-0731",
                "TGPT/future-enterprise-model-2029",
                "tgpt-v2/custom"
            ] {
                let tariff = policy.tariff(for: freeModel)
                try requirePricing(tariff?.isZero == true, "Expected default $0 tariff for \(freeModel)")
                let sample = TokenUsage(input: 100_000, output: 20_000, cacheCreate: 5_000, cacheRead: 50_000, cost: 99, additional: 10_000, costIsIncomplete: true)
                try requirePricing(tariff?.cost(for: sample) == 0, "Non-zero default cost for \(freeModel)")
            }
            for standardModel in ["claude-sonnet-4-6", "claude-opus-4-6", "gpt-5", "gemini-2.5-pro", "not-tgpt/custom", "router/tgpt/custom"] {
                try requirePricing(policy.tariff(for: standardModel) == nil, "Non-tgpt model \(standardModel) must not match default tgpt* rule")
            }

            let day = UsageDay(date: ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!, timezone: "UTC")
            let mixedSession = UsageSession(
                id: "mixed-tgpt-claude",
                models: ["claude-sonnet-4-6", "tgpt/brand-new-2029"],
                usage: .init(input: 3_000, output: 600, cost: 1.25, costIsIncomplete: true),
                modelBreakdowns: [
                    .init(id: "claude-sonnet-4-6", usage: .init(input: 1_000, output: 200, cost: 1.25, costIsIncomplete: false)),
                    .init(id: "tgpt/brand-new-2029", usage: .init(input: 2_000, output: 400, cost: 0, costIsIncomplete: true))
                ],
                agent: "claude",
                costReasons: [.missingPrice]
            )
            let snapshot = UsageSnapshot(generatedAt: Date(), day: day, sessions: [mixedSession])
            let applied = policy.applying(to: snapshot)
            try requirePricing(
                applied.totals.cost == 1.25 && applied.totals.costIsIncomplete != true && applied.sessions[0].costReasons == nil,
                "Default tgpt* rule did not clear missingPrice on tgpt breakdown or altered Claude cost"
            )

            // Verify user prefix override, per-model override, persistence, and reset in UsageStore.
            let suite = "LLMUsage.CustomPricing.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = UsageStore(defaults: defaults, demo: false, reloadWidget: {})
            try requirePricing(store.customPricingPolicy == .default && store.dataContext.customPricingFingerprint == nil,
                               "Fresh store must start with default custom pricing")
            try requirePricing(Set(CustomPricingPolicy.presetTGPTModels).isSubset(of: Set(store.knownTGPTModels)),
                               "Preset Nessy tgpt models missing from initial knownTGPTModels")
            let prefixTariff = CustomModelTariff(inputPerMillion: 1.0, outputPerMillion: 4.0, cacheReadPerMillion: 0.2, cacheWritePerMillion: 0, thoughtsPerMillion: 5.0)
            try requirePricing(store.setCustomPrefixTariff(prefixTariff, for: "tgpt*"), "Failed to save tgpt* prefix override")
            let specificTariff = CustomModelTariff(inputPerMillion: 2.0, outputPerMillion: 8.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 0, thoughtsPerMillion: nil)
            try requirePricing(store.setCustomModelTariff(specificTariff, for: "tgpt/qwen35-397b-a17b-fp8"), "Failed to save specific model tariff")
            try requirePricing(store.dataContext.customPricingFingerprint != nil, "Modified pricing must change dataContext fingerprint")

            let reloaded = UsageStore(defaults: defaults, demo: false, reloadWidget: {})
            try requirePricing(reloaded.customPricingPolicy.tariff(for: "tgpt/qwen35-397b-a17b-fp8")?.inputPerMillion == 2.0
                               && reloaded.customPricingPolicy.tariff(for: "tgpt/qwen36-35b-a3b-fp8")?.inputPerMillion == 1.0
                               && reloaded.customPricingPolicy.tariff(for: "claude-sonnet-4-6") == nil,
                               "Persisted custom pricing lost precedence or affected Claude")
            reloaded.removeCustomModelTariff(for: "tgpt/qwen35-397b-a17b-fp8")
            try requirePricing(reloaded.customPricingPolicy.tariff(for: "tgpt/qwen35-397b-a17b-fp8")?.inputPerMillion == 1.0,
                               "Removing specific tgpt override did not revert to tgpt* prefix rule")
            reloaded.resetCustomPrefixTariff(for: "tgpt")
            try requirePricing(reloaded.customPricingPolicy == .default && reloaded.dataContext.customPricingFingerprint == nil,
                               "Resetting tgpt* prefix did not restore built-in free default")
        }
        await check("Nessy: reads api_response strictly, ignores duplicate assistant.usageMetadata, errors, .runtime.json and history, and reconciles with chat") {
            let root = directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let nessyHome = root.appendingPathComponent(".nessy", isDirectory: true)
            let chatsDir = nessyHome.appendingPathComponent("projects/-Users-test-Documents-Nessy/chats", isDirectory: true)
            let historyDir = nessyHome.appendingPathComponent("history/abcd", isDirectory: true)
            try FileManager.default.createDirectory(at: chatsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

            let sessionID = "02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b"
            // Noise files that must never be counted.
            try Data(#"{"sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","pid":12345}"#.utf8)
                .write(to: chatsDir.appendingPathComponent("\(sessionID).runtime.json"))
            let ghostLine = #"{"uuid":"ghost-1","sessionId":"ghost-session","timestamp":"2026-09-28T09:00:00.000Z","type":"system","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_response","event.timestamp":"2026-09-28T09:00:00.000Z","response_id":"ghost","model":"tgpt/qwen36-35b-a3b-fp8","status_code":200,"duration_ms":10,"input_token_count":99999,"output_token_count":99999,"cached_content_token_count":0,"thoughts_token_count":0,"total_token_count":199998}}}"#
            try Data((ghostLine + "\n").utf8).write(to: historyDir.appendingPathComponent("ghost.jsonl"))

            let rows: [String] = [
                #"{"uuid":"u-1","parentUuid":null,"sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:10.000Z","type":"user","cwd":"/Users/test/Documents/Nessy","version":"0.13.12","message":{"role":"user","parts":[{"text":"Изучи репозиторий и запусти skill"}]}}"#,
                #"{"uuid":"a-1","parentUuid":"u-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:20.000Z","type":"assistant","cwd":"/Users/test/Documents/Nessy","model":"tgpt/qwen36-35b-a3b-fp8","message":{"role":"model","parts":[{"text":"Сначала проверю структуру проекта.","thought":true},{"text":"Запускаю инструмент skill."},{"functionCall":{"id":"call_1","name":"skill","args":{"skill":"using-superpowers"}}}]},"usageMetadata":{"promptTokenCount":11802,"candidatesTokenCount":98,"thoughtsTokenCount":0,"totalTokenCount":11900,"cachedContentTokenCount":5696}}"#,
                #"{"uuid":"s-1","parentUuid":"a-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:20.100Z","type":"system","cwd":"/Users/test/Documents/Nessy","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_response","event.timestamp":"2026-09-28T09:00:20.100Z","response_id":"resp-main-1","model":"tgpt/qwen36-35b-a3b-fp8","status_code":200,"duration_ms":1094,"input_token_count":11802,"output_token_count":98,"cached_content_token_count":5696,"thoughts_token_count":0,"total_token_count":11900,"prompt_id":"02fd6142#main#0","auth_type":"dp-auth"}}}"#,
                // Duplicate response_id must be deduplicated.
                #"{"uuid":"s-1-dup","parentUuid":"a-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:20.200Z","type":"system","cwd":"/Users/test/Documents/Nessy","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_response","event.timestamp":"2026-09-28T09:00:20.200Z","response_id":"resp-main-1","model":"tgpt/qwen36-35b-a3b-fp8","status_code":200,"duration_ms":1094,"input_token_count":11802,"output_token_count":98,"cached_content_token_count":5696,"thoughts_token_count":0,"total_token_count":11900,"prompt_id":"02fd6142#main#0","auth_type":"dp-auth"}}}"#,
                #"{"uuid":"tr-1","parentUuid":"a-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:23.000Z","type":"tool_result","cwd":"/Users/test/Documents/Nessy","message":{"role":"user","parts":[{"functionResponse":{"id":"call_1","name":"skill","response":{"output":"Skill loaded successfully"}}}]}}"#,
                #"{"uuid":"tc-1","parentUuid":"tr-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:23.050Z","type":"system","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.tool_call","event.timestamp":"2026-09-28T09:00:23.050Z","function_name":"skill","duration_ms":2900,"status":"success","success":true}}}"#,
                // Subagent call on a second tgpt model with thinking tokens.
                #"{"uuid":"sub-1","parentUuid":"tr-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:30.000Z","type":"system","cwd":"/Users/test/Documents/Nessy","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_response","event.timestamp":"2026-09-28T09:00:30.000Z","response_id":"resp-sub-1","model":"tgpt/deepseek-v4-flash-0731","status_code":200,"duration_ms":850,"input_token_count":4000,"output_token_count":300,"cached_content_token_count":1000,"thoughts_token_count":200,"total_token_count":4500,"prompt_id":"02fd6142#sub#0","auth_type":"dp-auth","subagent_name":"managed-auto-memory-extractor"}}}"#,
                // Non-200 api_response and api_error must be excluded from token/cost totals.
                #"{"uuid":"err-500","parentUuid":"tr-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:35.000Z","type":"system","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_response","event.timestamp":"2026-09-28T09:00:35.000Z","response_id":"resp-fail","model":"tgpt/qwen36-35b-a3b-fp8","status_code":503,"duration_ms":200,"input_token_count":5000,"output_token_count":0,"cached_content_token_count":0,"thoughts_token_count":0,"total_token_count":5000}}}"#,
                #"{"uuid":"err-abort","parentUuid":"tr-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:40.000Z","type":"system","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy-cli.api_error","event.timestamp":"2026-09-28T09:00:40.000Z","response_id":"","model":"tgpt/qwen36-35b-a3b-fp8","duration_ms":414,"error_message":"Request was aborted.","error_type":"APIUserAbortError"}}}"#,
                #"{"uuid":"attr-1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-28T09:00:45.000Z","type":"system","subtype":"attribution_snapshot","systemPayload":{"snapshot":{"type":"attribution-snapshot","version":1,"promptCount":1}}}"#
            ]
            let logFile = chatsDir.appendingPathComponent("\(sessionID).jsonl")
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: logFile)

            let env = ["HOME": root.path, "NESSY_DATA_DIR": nessyHome.path]
            let day = UsageDay(date: ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!, timezone: "UTC")
            let fetched = try await NessyUsageService.fetchSessions(
                day: day,
                environment: env,
                customPricing: .default,
                catalogPrices: [:]
            )
            try requirePricing(fetched.sessions.count == 1, "Expected 1 Nessy session, got \(fetched.sessions.count)")
            let session = fetched.sessions[0]
            // Uncached input = (11802 - 5696) + (4000 - 1000) = 6106 + 3000 = 9106
            // Cache read = 5696 + 1000 = 6696
            // Output = 98 + 300 = 398
            // Additional (thoughts) = 0 + 200 = 200
            // Total = 9106 + 6696 + 398 + 200 = 16400 == 11900 + 4500 (no double count!)
            try requirePricing(
                session.sourceID == "nessy"
                    && session.sourceLabel == "Nessy"
                    && session.projectPath == "/Users/test/Documents/Nessy"
                    && session.usage.input == 9_106
                    && session.usage.cacheRead == 6_696
                    && session.usage.output == 398
                    && session.usage.additional == 200
                    && session.usage.total == 16_400
                    && session.usage.cost == 0
                    && session.usage.costIsIncomplete != true
                    && session.modelBreakdowns.count == 2,
                "Unexpected Nessy token or default $0 accounting: \(session)"
            )

            // Verify custom pricing formula: (input - cached)*p_in + cached*p_cache + output*p_out + thoughts*p_thoughts
            var custom = CustomPricingPolicy.default
            custom.prefixOverrides["tgpt"] = CustomModelTariff(
                inputPerMillion: 1.0,
                outputPerMillion: 2.0,
                cacheReadPerMillion: 0.5,
                cacheWritePerMillion: 0,
                thoughtsPerMillion: 3.0,
                isUserModified: true
            )
            custom.modelOverrides["tgpt/deepseek-v4-flash-0731"] = CustomModelTariff(
                inputPerMillion: 10.0,
                outputPerMillion: 20.0,
                cacheReadPerMillion: 2.0,
                cacheWritePerMillion: 0,
                thoughtsPerMillion: 30.0,
                isUserModified: true
            )
            let pricedCustom = try await NessyUsageService.fetchSessions(
                day: day,
                environment: env,
                customPricing: custom,
                catalogPrices: [:]
            ).sessions[0]
            // qwen36: 6106*1e-6 + 5696*0.5e-6 + 98*2e-6 + 0 = 0.006106 + 0.002848 + 0.000196 = 0.009150
            // deepseek: 3000*10e-6 + 1000*2e-6 + 300*20e-6 + 200*30e-6 = 0.030 + 0.002 + 0.006 + 0.006 = 0.044
            // sum = 0.05315
            try requirePricing(abs(pricedCustom.usage.cost - 0.05315) < 1e-9 && pricedCustom.usage.costIsIncomplete != true,
                               "Custom Nessy cost mismatch: \(pricedCustom.usage.cost)")

            // Verify SessionChatView transcript pipeline & 100% reconciliation with session totals!
            let archiveDir = root.appendingPathComponent("archive", isDirectory: true)
            let archive = TranscriptPricingArchive(directory: archiveDir)
            let configData = try CCUsagePricingConfiguration.contents(prices: [:], customPricing: custom, environment: env)
            let key = try archive.save(configuration: configData, customPricing: custom, environment: env)
            let loadedTranscript = try await TranscriptService(home: root, environment: env).load(session: pricedCustom)
            let pricedTranscript = try await TranscriptCostService(runtime: nil, archive: archive, customPricing: custom)
                .price(loadedTranscript, source: "nessy", customPath: "", pricingKey: key, timezone: "UTC")

            let assistantEvents = pricedTranscript.events.filter { $0.kind == .assistant && !$0.isUsageOnly }
            try requirePricing(assistantEvents.count == 1
                               && !assistantEvents[0].text.contains("Сначала проверю")
                               && assistantEvents[0].thinking?.text.contains("Сначала проверю") == true,
                               "Nessy thinking part leaked into assistant text or was lost")
            let toolEvents = pricedTranscript.events.filter { $0.kind == .tool && !$0.isToolResultOnly }
            try requirePricing(toolEvents.count == 1 && toolEvents[0].hasResult && toolEvents[0].output.contains("Skill loaded successfully"),
                               "Nessy functionCall and tool_result were not linked")
            let errorEvents = pricedTranscript.events.filter { $0.service?.kind == .apiError && $0.isError }
            try requirePricing(errorEvents.count == 2, "Expected 2 Nessy API error service events, got \(errorEvents.count)")

            let summary = TranscriptUsageSummary(transcript: pricedTranscript, day: day, policy: .init())
            try requirePricing(summary.reconciles(with: pricedCustom.usage, transcript: pricedTranscript),
                               "Nessy transcript summary did not reconcile with session usage: \(summary.reported) vs \(pricedCustom.usage)")
        }
    }

    /// Uses the installed CLI but only synthetic logs; proxy failure affects this child alone.
    static func liveCheck(executablePath: String = "") async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = try await CCUsageExecutableResolver().resolve(customPath: executablePath)
        let claude = directory.appendingPathComponent("claude")
        let project = claude.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let wrapper = directory.appendingPathComponent("ccusage")
        let script = """
        #!/bin/sh
        export CLAUDE_CONFIG_DIR=\(quote(claude.path))
        export XDG_CACHE_HOME=\(quote(directory.appendingPathComponent("http").path))
        export PATH=\(quote(executable.deletingLastPathComponent().path)):$PATH
        export HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
        export https_proxy=$HTTPS_PROXY http_proxy=$HTTP_PROXY all_proxy=$ALL_PROXY NO_PROXY= no_proxy=
        exec \(quote(executable.path)) "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        func entry(_ index: Int, model: String = model, input: Int = 1000, fast: Bool = false, oneHour: Bool = false) throws -> Data {
            var usage: [String: Any] = ["input_tokens": input, "output_tokens": 1000,
                                      "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 1000]
            if fast { usage["speed"] = "fast" }
            if oneHour { usage["cache_creation"] = ["ephemeral_5m_input_tokens": 0, "ephemeral_1h_input_tokens": 1000] }
            let json: [String: Any] = ["type": "assistant", "timestamp": "2026-09-29T12:00:00Z",
                "sessionId": "pricing-\(index)", "requestId": "request-\(index)",
                "message": ["id": "message-\(index)", "model": model, "usage": usage]]
            return try JSONSerialization.data(withJSONObject: json) + Data([10])
        }
        let log = project.appendingPathComponent("pricing.jsonl")
        try entry(1).write(to: log)
        let day = UsageDay(date: ISO8601DateFormatter().date(from: "2026-09-29T12:00:00Z")!, timezone: "UTC")
        let server = PricingServer([.init(status: 200, data: catalog, etag: "v1")])
        let cacheDirectory = directory.appendingPathComponent("pricing")
        let service = CCUsageService(runtime: nil, pricing: ClaudePricingCache(directory: cacheDirectory, fetch: server.fetch))
        let first = try await service.fetch(day: day, customPath: wrapper.path)
        try requirePricing(abs(first.totals.cost - 0.0147) < 0.0000001 && first.totals.costIsIncomplete != true,
                           "Real CLI ignored cached base/cache-read/cache-write rates")
        let restarted = CCUsageService(runtime: nil, pricing: ClaudePricingCache(directory: cacheDirectory, fetch: server.fetch))
        let offline = try await restarted.fetch(day: day, customPath: wrapper.path)
        try requirePricing(offline.totals == first.totals, "Offline restart changed identical usage")
        try (entry(1) + entry(2)).write(to: log)
        let growing = try await restarted.fetch(day: day, customPath: wrapper.path)
        try requirePricing(growing.totals.total == first.totals.total * 2 && abs(growing.totals.cost - 0.0294) < 0.0000001,
                           "New offline usage was frozen at the last report's cost")
        try entry(3, input: 300_000, fast: true).write(to: log)
        let longFast = try await restarted.fetch(day: day, customPath: wrapper.path)
        try requirePricing(abs(longFast.totals.cost - 1.6254) < 0.0000001, "Cached long-context/Fast rates changed CLI calculation")
        try entry(4, oneHour: true).write(to: log)
        let oneHour = try await restarted.fetch(day: day, customPath: wrapper.path)
        try requirePricing(abs(oneHour.totals.cost - 0.0162) < 0.0000001, "One-hour cache-write pricing was lost")
        print("  cached pricing: 4,000 tokens = $0.0147; offline restart unchanged; 8,000 tokens = $0.0294")

        // Reproduce #10 with the actual public catalog, then block both price fetch paths.
        try (entry(5, model: "claude-sonnet-5-5") + entry(6, model: "claude-sonnet-4-6")).write(to: log)
        var environment = ProcessRunner.environment(for: executable)
        environment["CLAUDE_CONFIG_DIR"] = claude.path
        environment["XDG_CACHE_HOME"] = directory.appendingPathComponent("http-online").path
        let baseline = try await ProcessRunner().run(executable: executable,
            arguments: CCUsageService.arguments(for: day, report: .claude), environment: environment)
        let online = try CCUsageDecoder.decode(baseline.stdout, day: day, report: .claude)
        try requirePricing(online.totals.costIsIncomplete != true, "Live baseline has no prices; cannot verify parity")
        let liveDirectory = directory.appendingPathComponent("live-pricing")
        let liveCache = ClaudePricingCache(directory: liveDirectory)
        let live = try await CCUsageService(runtime: nil, pricing: liveCache).fetch(day: day, customPath: wrapper.path)
        let noNetwork = ClaudePricingCache(directory: liveDirectory) { _ in throw URLError(.notConnectedToInternet) }
        let liveOffline = try await CCUsageService(runtime: nil, pricing: noNetwork).fetch(day: day, customPath: wrapper.path)
        try requirePricing(live.totals == liveOffline.totals && live.totals.total == online.totals.total
            && abs(live.totals.cost - online.totals.cost) < 0.0000001 && liveOffline.totals.costIsIncomplete != true,
                           "Online CLI and persisted public Claude tariffs disagree")
        print("  live catalog: \(online.totals.total) tokens, online $\(online.totals.cost), offline $\(liveOffline.totals.cost)")
    }
}
