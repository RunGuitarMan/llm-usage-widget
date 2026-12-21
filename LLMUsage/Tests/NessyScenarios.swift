import Foundation
#if SWIFT_PACKAGE
@testable import LLMUsageCore
#elseif !PORTABLE_CHECKS
@testable import LLMUsage
#endif

private struct NessyScenarioFailure: Error, CustomStringConvertible { var description: String }
private func requireNessy(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw NessyScenarioFailure(description: message) }
}

enum NessyScenarios {
    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LLMUsage-Nessy-\(UUID().uuidString)", isDirectory: true)
    }

    private static func apiResponseLine(
        uuid: String,
        parentUUID: String? = "parent-1",
        sessionID: String,
        timestamp: String,
        cwd: String = "/Users/dev/Projects/nessy-app",
        responseID: String,
        model: String,
        statusCode: Int = 200,
        durationMS: Int = 1000,
        input: Int,
        output: Int,
        cached: Int = 0,
        thoughts: Int = 0,
        total: Int? = nil,
        subagent: String? = nil,
        eventPrefix: String = "nessy-cli"
    ) -> String {
        let computedTotal = total ?? (input + output + thoughts)
        var uiEvent: [String: Any] = [
            "event.name": "\(eventPrefix).api_response",
            "event.timestamp": timestamp,
            "response_id": responseID,
            "model": model,
            "status_code": statusCode,
            "duration_ms": durationMS,
            "input_token_count": input,
            "output_token_count": output,
            "cached_content_token_count": cached,
            "thoughts_token_count": thoughts,
            "total_token_count": computedTotal,
            "prompt_id": "\(sessionID)#slot#0",
            "auth_type": "dp-auth"
        ]
        if let subagent { uiEvent["subagent_name"] = subagent }
        var root: [String: Any] = [
            "uuid": uuid,
            "sessionId": sessionID,
            "timestamp": timestamp,
            "type": "system",
            "cwd": cwd,
            "version": "0.13.12",
            "subtype": "ui_telemetry",
            "systemPayload": ["uiEvent": uiEvent]
        ]
        if let parentUUID { root["parentUuid"] = parentUUID } else { root["parentUuid"] = NSNull() }
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor static func run(check: (String, () async throws -> Void) async -> Void) async {
        await check("Nessy: assistant.usageMetadata alone never bills tokens; only status 200 api_response counts") {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let chats = root.appendingPathComponent(".nessy/projects/-Users-dev-OnlyAssistant/chats", isDirectory: true)
            try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)

            let onlyAssistant = [
                #"{"uuid":"u1","sessionId":"s-assistant-only","timestamp":"2026-09-28T10:00:00Z","type":"user","cwd":"/Users/dev/OnlyAssistant","message":{"role":"user","parts":[{"text":"hi"}]}}"#,
                #"{"uuid":"a1","sessionId":"s-assistant-only","timestamp":"2026-09-28T10:00:02Z","type":"assistant","cwd":"/Users/dev/OnlyAssistant","model":"tgpt/qwen35-397b-a17b-fp8","message":{"role":"model","parts":[{"text":"hello"}]},"usageMetadata":{"promptTokenCount":5000,"candidatesTokenCount":200,"thoughtsTokenCount":50,"totalTokenCount":5250,"cachedContentTokenCount":1000}}"#,
                #"{"uuid":"s-slash","sessionId":"s-assistant-only","timestamp":"2026-09-28T10:00:03Z","type":"system","subtype":"slash_command","systemPayload":{"command":"/help"}}"#,
                apiResponseLine(uuid: "err1", sessionID: "s-assistant-only", timestamp: "2026-09-28T10:00:04Z", responseID: "r-err", model: "tgpt/qwen35-397b-a17b-fp8", statusCode: 429, input: 5000, output: 0)
            ].joined(separator: "\n") + "\n"
            try Data(onlyAssistant.utf8).write(to: chats.appendingPathComponent("s-assistant-only.jsonl"))

            let day = UsageDay(date: FastISO8601.parse("2026-09-28T12:00:00Z")!, timezone: "UTC")
            let env = ["HOME": root.path, "NESSY_DATA_DIR": root.appendingPathComponent(".nessy").path]
            let fetched = try await NessyUsageService.fetchSessions(day: day, environment: env, customPricing: .default, catalogPrices: [:])
            try requireNessy(fetched.sessions.isEmpty, "Assistant usageMetadata or HTTP 429 api_response leaked into billed sessions")
            try requireNessy(fetched.discoveredModels.contains("tgpt/qwen35-397b-a17b-fp8"), "Model discovery missed assistant/error model")
        }

        await check("Nessy: resumed session across midnight splits strictly by timezone and tolerates corrupt lines") {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let dirA = root.appendingPathComponent("store-a/projects/-Users-dev-ProjA/chats", isDirectory: true)
            let dirB = root.appendingPathComponent("store-b/projects/-Users-dev-ProjB/chats", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

            // 2026-09-28T22:30:00Z is still 2026-09-28 in UTC, but 2026-09-29 01:30 in Europe/Moscow (+03:00)!
            let resumedID = "714a333d-7770-49ca-b691-950e325b62a9"
            let linesA = [
                apiResponseLine(uuid: "c1", sessionID: resumedID, timestamp: "2026-09-28T15:00:00.000Z", cwd: "/Users/dev/ProjA", responseID: "resp-day1", model: "tgpt/qwen36-35b-a3b-fp8", input: 2000, output: 100, cached: 500, thoughts: 50),
                "{corrupt json line with broken tail {{{",
                apiResponseLine(uuid: "c2", sessionID: resumedID, timestamp: "2026-09-28T22:30:00.000Z", cwd: "/Users/dev/ProjA-resumed", responseID: "resp-late", model: "tgpt/deepseek-v4-flash-0731", input: 3000, output: 200, cached: 1000, thoughts: 0)
            ].joined(separator: "\n") + "\n"
            try Data(linesA.utf8).write(to: dirA.appendingPathComponent("\(resumedID).jsonl"))

            let otherID = "e8cbf65d-39f9-4462-9824-787583d80167"
            let linesB = apiResponseLine(uuid: "b1", sessionID: otherID, timestamp: "2026-09-28T16:00:00.000Z", cwd: "/Users/dev/ProjB", responseID: "resp-b1", model: "tgpt/qwen35-397b-a17b-fp8", input: 1000, output: 50, cached: 200, thoughts: 0) + "\n"
            try Data(linesB.utf8).write(to: dirB.appendingPathComponent("\(otherID).jsonl"))

            let env = ["NESSY_HOME": " \(root.appendingPathComponent("store-a").path) , \(root.appendingPathComponent("store-b").path) "]
            let utcDay = UsageDay(date: FastISO8601.parse("2026-09-28T12:00:00Z")!, timezone: "UTC")
            let moscowDay1 = UsageDay(date: FastISO8601.parse("2026-09-28T12:00:00Z")!, timezone: "Europe/Moscow")
            let moscowDay2 = moscowDay1.adding(days: 1)

            let utcSessions = try await NessyUsageService.fetchSessions(day: utcDay, environment: env, customPricing: .default, catalogPrices: [:]).sessions
            try requireNessy(utcSessions.count == 2, "Comma-separated NESSY_HOME failed to load both stores")
            let utcResumed = utcSessions.first { $0.rawID == resumedID }!
            // Both calls belong to 2026-09-28 in UTC: (1500+2000) input + (500+1000) cacheRead + (100+200) output + 50 thoughts = 5350
            try requireNessy(utcResumed.usage.total == 5_350 && utcResumed.models.count == 2 && utcResumed.projectPath == "/Users/dev/ProjA-resumed",
                             "UTC day missed late call or latest cwd: \(utcResumed)")

            let msk1 = try await NessyUsageService.fetchSessions(day: moscowDay1, environment: env, customPricing: .default, catalogPrices: [:]).sessions
            let msk1Resumed = msk1.first { $0.rawID == resumedID }!
            try requireNessy(msk1Resumed.usage.total == 2_150 && msk1Resumed.models == ["tgpt/qwen36-35b-a3b-fp8"],
                             "Europe/Moscow day 1 leaked post-midnight resumed call: \(msk1Resumed)")

            let msk2 = try await NessyUsageService.fetchSessions(day: moscowDay2, environment: env, customPricing: .default, catalogPrices: [:]).sessions
            try requireNessy(msk2.count == 1 && msk2[0].rawID == resumedID && msk2[0].usage.total == 3_200 && msk2[0].models == ["tgpt/deepseek-v4-flash-0731"],
                             "Europe/Moscow day 2 missed post-midnight resumed call: \(msk2)")
        }

        await check("Nessy: non-tgpt unknown model reports missingPrice until user adds custom tariff") {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let chats = root.appendingPathComponent(".nessy/projects/-Users-dev-Custom/chats", isDirectory: true)
            try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
            let line = apiResponseLine(uuid: "x1", sessionID: "s-custom", timestamp: "2026-09-28T12:00:00Z", responseID: "r-custom", model: "corp-internal/llama-custom-70b", input: 10_000, output: 2_000, cached: 4_000, thoughts: 1_000) + "\n"
            try Data(line.utf8).write(to: chats.appendingPathComponent("s-custom.jsonl"))

            let env = ["NESSY_DATA_DIR": root.appendingPathComponent(".nessy").path]
            let day = UsageDay(date: FastISO8601.parse("2026-09-28T12:00:00Z")!, timezone: "UTC")
            let unpriced = try await NessyUsageService.fetchSessions(day: day, environment: env, customPricing: .default, catalogPrices: [:]).sessions[0]
            try requireNessy(unpriced.usage.costIsIncomplete == true && unpriced.costReasons == [.missingPrice]
                             && unpriced.visibleCostDiagnostics.first?.unpricedTokens == 13_000,
                             "Unknown non-tgpt model did not report missingPrice diagnostic")

            var withCustom = CustomPricingPolicy.default
            withCustom.modelOverrides["corp-internal/llama-custom-70b"] = CustomModelTariff(
                inputPerMillion: 2.0,
                outputPerMillion: 6.0,
                cacheReadPerMillion: 0.5,
                cacheWritePerMillion: 0,
                thoughtsPerMillion: nil, // nil -> uses outputPerMillion (6.0)
                isUserModified: true
            )
            let priced = try await NessyUsageService.fetchSessions(day: day, environment: env, customPricing: withCustom, catalogPrices: [:]).sessions[0]
            // uncached=6000 * 2e-6 ($0.012) + cached=4000 * 0.5e-6 ($0.002) + output=2000 * 6e-6 ($0.012) + thoughts=1000 * 6e-6 ($0.006) = $0.032
            try requireNessy(priced.usage.costIsIncomplete != true && abs(priced.usage.cost - 0.032) < 1e-9 && priced.costReasons == nil,
                             "Custom non-tgpt override failed: \(priced.usage)")
        }

        await check("Nessy: allAgents vs claudeOnly integration in CCUsageService with UsageStore custom pricing") {
            let cli = try RegressionCLI()
            defer { cli.remove() }
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let chats = root.appendingPathComponent(".nessy/projects/-Users-dev-Enterprise/chats", isDirectory: true)
            try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
            let nessyLog = [
                #"{"uuid":"u1","sessionId":"nessy-sess-1","timestamp":"2026-09-28T11:00:00Z","type":"user","cwd":"/Users/dev/Enterprise","message":{"role":"user","parts":[{"text":"Check status"}]}}"#,
                #"{"uuid":"a1","parentUuid":"u1","sessionId":"nessy-sess-1","timestamp":"2026-09-28T11:00:02Z","type":"assistant","cwd":"/Users/dev/Enterprise","model":"tgpt/qwen36-35b-a3b-fp8","message":{"role":"model","parts":[{"text":"All green."}]}}"#,
                apiResponseLine(uuid: "s1", parentUUID: "a1", sessionID: "nessy-sess-1", timestamp: "2026-09-28T11:00:02Z", cwd: "/Users/dev/Enterprise", responseID: "resp-e1", model: "tgpt/qwen36-35b-a3b-fp8", input: 5_000, output: 500, cached: 1_000, thoughts: 0)
            ].joined(separator: "\n") + "\n"
            try Data(nessyLog.utf8).write(to: chats.appendingPathComponent("nessy-sess-1.jsonl"))

            var env = ProcessRunner.environment(for: URL(fileURLWithPath: cli.executable))
            env["HOME"] = root.path
            env["NESSY_DATA_DIR"] = root.appendingPathComponent(".nessy").path
            let service = CCUsageService(runtime: nil, pricing: EmptyPricingFixture(), environment: env, includeNessy: true)
            let day = UsageDay(date: FastISO8601.parse("2026-09-28T18:00:00Z")!, timezone: "UTC")

            let claudeOnly = try await service.fetch(day: day, customPath: cli.executable, mode: .claudeOnly)
            try requireNessy(!claudeOnly.sessions.contains { $0.sourceID == "nessy" }, "Nessy leaked into claudeOnly mode")

            let allDefault = try await service.fetch(day: day, customPath: cli.executable, mode: .allAgents)
            let nessyDefault = allDefault.sessions.first { $0.sourceID == "nessy" }
            try requireNessy(nessyDefault != nil && nessyDefault?.usage.total == 5_500 && nessyDefault?.usage.cost == 0 && nessyDefault?.usage.costIsIncomplete != true,
                             "Nessy missing or non-zero in allAgents default mode: \(String(describing: nessyDefault))")

            var paidTGPT = CustomPricingPolicy.default
            paidTGPT.prefixOverrides["tgpt"] = CustomModelTariff(inputPerMillion: 2.0, outputPerMillion: 10.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 0, thoughtsPerMillion: 10.0, isUserModified: true)
            let allCustom = try await service.fetch(day: day, customPath: cli.executable, mode: .allAgents, customPricing: paidTGPT)
            let nessyCustom = allCustom.sessions.first { $0.sourceID == "nessy" }!
            // 4000 * 2e-6 ($0.008) + 1000 * 0.5e-6 ($0.0005) + 500 * 10e-6 ($0.005) = $0.0135
            try requireNessy(abs(nessyCustom.usage.cost - 0.0135) < 1e-9, "Custom tgpt* tariff did not update Nessy session in CCUsageService: \(nessyCustom.usage.cost)")
            // Claude fixture cost ($2) must remain unchanged!
            let claudeSession = allCustom.sessions.first { $0.sourceID == "claude" }!
            try requireNessy(claudeSession.usage.cost == 2.0, "tgpt* custom tariff altered Claude session cost: \(claudeSession.usage.cost)")
        }

        await check("Nessy: current nessy.api_response schema, session subfolders and usage_record/tmp exclusion") {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let nessyHome = root.appendingPathComponent(".nessy", isDirectory: true)
            let projectDir = nessyHome.appendingPathComponent("projects/-Users-dev-CurrentNessy", isDirectory: true)
            let chatsDir = projectDir.appendingPathComponent("chats", isDirectory: true)
            let sid = "c7849b05-e933-4d34-a0d9-9e0e4b549b12"
            let childDir = projectDir.appendingPathComponent(sid, isDirectory: true)
            let usageDir = nessyHome.appendingPathComponent("usage", isDirectory: true)
            let tmpDir = nessyHome.appendingPathComponent("tmp", isDirectory: true)
            for dir in [chatsDir, childDir, usageDir, tmpDir] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let mainLines = [
                #"{"uuid":"u1","sessionId":"c7849b05-e933-4d34-a0d9-9e0e4b549b12","timestamp":"2026-12-21T14:26:30Z","type":"user","cwd":"/Users/dev/CurrentNessy","message":{"role":"user","parts":[{"text":"Inspect repo"}]}}"#,
                #"{"uuid":"lc1","sessionId":"c7849b05-e933-4d34-a0d9-9e0e4b549b12","timestamp":"2026-12-21T14:26:31Z","type":"system","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"request_lifecycle","phase":"start"}}}"#,
                #"{"uuid":"a1","parentUuid":"u1","sessionId":"c7849b05-e933-4d34-a0d9-9e0e4b549b12","timestamp":"2026-12-21T14:26:33Z","type":"assistant","cwd":"/Users/dev/CurrentNessy","model":"tgpt/qwen35-397b-a17b-fp8","message":{"role":"model","parts":[{"text":"Checking...","thought":true},{"text":"Done."}]},"usageMetadata":{"promptTokenCount":12000,"candidatesTokenCount":300,"thoughtsTokenCount":150,"totalTokenCount":12450,"cachedContentTokenCount":8000}}"#,
                #"{"uuid":"s1","parentUuid":"a1","sessionId":"c7849b05-e933-4d34-a0d9-9e0e4b549b12","timestamp":"2026-12-21T14:26:33Z","type":"system","cwd":"/Users/dev/CurrentNessy","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"nessy.api_response","event.timestamp":"2026-12-21T14:26:33Z","response_id":"modern-r1","execution_id":"exec-1","model":"tgpt/qwen35-397b-a17b-fp8","status_code":200,"duration_ms":1800,"ttft_ms":420,"generation_ms":1380,"input_token_count":12000,"output_token_count":300,"cached_content_token_count":8000,"thoughts_token_count":150,"total_token_count":12450,"prompt_id":"c7849b05#0#0","auth_type":"dp-auth"}}}"#
            ].joined(separator: "\n") + "\n"
            try Data(mainLines.utf8).write(to: chatsDir.appendingPathComponent("\(sid).jsonl"))

            // Child folder under projects/<project>/<sid>/ with one duplicate response_id and one distinct subagent response
            let childLines = [
                apiResponseLine(uuid: "s1-copy", sessionID: sid, timestamp: "2026-12-21T14:26:33Z", cwd: "/Users/dev/CurrentNessy", responseID: "modern-r1", model: "tgpt/qwen35-397b-a17b-fp8", input: 12_000, output: 300, cached: 8_000, thoughts: 150, eventPrefix: "nessy"),
                apiResponseLine(uuid: "s2-sub", sessionID: sid, timestamp: "2026-12-21T14:26:35Z", cwd: "/Users/dev/CurrentNessy", responseID: "modern-r2", model: "tgpt/qwen36-35b-a3b-fp8", input: 4_000, output: 100, cached: 1_000, thoughts: 50, subagent: "researcher", eventPrefix: "nessy")
            ].joined(separator: "\n") + "\n"
            try Data(childLines.utf8).write(to: childDir.appendingPathComponent("subagent.jsonl"))

            // Noise outside projects/ (`usage_record.jsonl`, `usage/*.jsonl`, `tmp/*.jsonl`) must be ignored!
            let noise = apiResponseLine(uuid: "noise-1", sessionID: "ghost-noise", timestamp: "2026-12-21T14:27:00Z", responseID: "ghost-r", model: "tgpt/qwen35-397b-a17b-fp8", input: 99_999, output: 99_999, eventPrefix: "nessy") + "\n"
            try Data(noise.utf8).write(to: nessyHome.appendingPathComponent("usage_record.jsonl"))
            try Data(noise.utf8).write(to: usageDir.appendingPathComponent("u1.jsonl"))
            try Data(noise.utf8).write(to: tmpDir.appendingPathComponent("t1.jsonl"))

            let env = ["HOME": root.path, "NESSY_DATA_DIR": nessyHome.path]
            let day = UsageDay(date: FastISO8601.parse("2026-12-21T18:00:00Z")!, timezone: "UTC")
            let result = try await NessyUsageService.fetchSessions(day: day, environment: env, customPricing: .default, catalogPrices: [:])
            try requireNessy(result.sessions.count == 1 && result.sessions[0].rawID == sid,
                             "Expected 1 Nessy session, got \(result.sessions.map(\.id))")
            // modern-r1 (12450) + modern-r2 (4150) = 16600 tokens, $0 complete cost
            let sess = result.sessions[0]
            try requireNessy(sess.usage.total == 16_600 && sess.usage.input == 7_000 && sess.usage.cacheRead == 9_000
                             && sess.usage.output == 400 && sess.usage.additional == 200
                             && sess.usage.cost == 0 && sess.usage.costIsIncomplete != true,
                             "Modern nessy.api_response token math or deduplication failed: \(sess.usage)")

            // TranscriptService must prefer chats/<sid>.jsonl as primary conversation over <sid>/subagent.jsonl!
            let chat = try await TranscriptService(home: root, environment: env).load(session: sess)
            try requireNessy(chat.files.first?.lastPathComponent == "\(sid).jsonl",
                             "TranscriptService picked auxiliary file over chats/<sid>.jsonl: \(chat.files)")
            try requireNessy(chat.requests.count == 1 && chat.requests[0].usage.total == 12_450,
                             "Main chat transcript failed to parse nessy.api_response: \(chat.requests)")
            let answer = chat.events.first { $0.kind == .assistant }
            try requireNessy(answer?.timing?.duration == 1.8 && answer?.timing?.timeToFirstToken == 0.42,
                             "Modern nessy.api_response duration_ms / ttft_ms timing lost: \(String(describing: answer?.timing))")
        }
    }

    /// Real bundled/installed `ccusage` CLI end-to-end integration test with synthetic Claude + Nessy + tgpt logs.
    static func liveCheck(executablePath: String = "") async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try await CCUsageExecutableResolver().resolve(customPath: executablePath)

        let claudeDir = root.appendingPathComponent(".claude/projects/fixture", isDirectory: true)
        let nessyDir = root.appendingPathComponent(".nessy/projects/-Users-dev-NessyLive/chats", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nessyDir, withIntermediateDirectories: true)

        // Claude session mixing standard paid `claude-pricing-fixture-999` and enterprise free `tgpt/claude-gateway-1`
        let claudeEntries: [[String: Any]] = [
            [
                "type": "assistant",
                "timestamp": "2026-09-29T12:00:00Z",
                "sessionId": "claude-mixed-1",
                "requestId": "req-claude-paid",
                "message": [
                    "id": "msg-claude-paid",
                    "model": PricingScenarios.model,
                    "role": "assistant",
                    "usage": ["input_tokens": 1000, "output_tokens": 1000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0]
                ]
            ],
            [
                "type": "assistant",
                "timestamp": "2026-09-29T12:01:00Z",
                "sessionId": "claude-mixed-1",
                "requestId": "req-claude-tgpt",
                "message": [
                    "id": "msg-claude-tgpt",
                    "model": "tgpt/claude-gateway-1",
                    "role": "assistant",
                    "usage": ["input_tokens": 50_000, "output_tokens": 10_000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 20_000]
                ]
            ]
        ]
        let claudeData = try claudeEntries.reduce(into: Data()) { acc, obj in
            acc += try JSONSerialization.data(withJSONObject: obj)
            acc.append(10)
        }
        try claudeData.write(to: claudeDir.appendingPathComponent("claude-mixed-1.jsonl"))

        // Nessy session with two tgpt models (main agent + subagent)
        let nessySessionID = "02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b"
        let nessyLines = [
            #"{"uuid":"u1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-29T12:05:00Z","type":"user","cwd":"/Users/dev/NessyLive","message":{"role":"user","parts":[{"text":"Analyze project"}]}}"#,
            #"{"uuid":"a1","parentUuid":"u1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-09-29T12:05:03Z","type":"assistant","cwd":"/Users/dev/NessyLive","model":"tgpt/qwen35-397b-a17b-fp8","message":{"role":"model","parts":[{"text":"Thinking...","thought":true},{"text":"Report ready."}]},"usageMetadata":{"promptTokenCount":20000,"candidatesTokenCount":1000,"thoughtsTokenCount":500,"totalTokenCount":21500,"cachedContentTokenCount":5000}}"#,
            apiResponseLine(uuid: "s1", parentUUID: "a1", sessionID: nessySessionID, timestamp: "2026-09-29T12:05:03Z", cwd: "/Users/dev/NessyLive", responseID: "live-r1", model: "tgpt/qwen35-397b-a17b-fp8", input: 20_000, output: 1_000, cached: 5_000, thoughts: 500, eventPrefix: "nessy"),
            apiResponseLine(uuid: "s2", parentUUID: "a1", sessionID: nessySessionID, timestamp: "2026-09-29T12:05:05Z", cwd: "/Users/dev/NessyLive", responseID: "live-r2", model: "tgpt/deepseek-v4-flash-0731", input: 10_000, output: 500, cached: 2_000, thoughts: 0, subagent: "managed-auto-memory-extractor")
        ].joined(separator: "\n") + "\n"
        try Data(nessyLines.utf8).write(to: nessyDir.appendingPathComponent("\(nessySessionID).jsonl"))

        var env = ProcessRunner.environment(for: executable)
        env["HOME"] = root.path
        env["CLAUDE_CONFIG_DIR"] = root.appendingPathComponent(".claude").path
        env["NESSY_DATA_DIR"] = root.appendingPathComponent(".nessy").path
        env["XDG_CACHE_HOME"] = root.appendingPathComponent("xdg-cache").path
        // Isolate all other agent directories to empty temp paths so host machine logs never interfere.
        for (source, info) in TranscriptSource.all where source != "claude" && source != "nessy" {
            env[info.variable] = root.appendingPathComponent("empty-\(source)").path
        }

        let pricingCache = ClaudePricingCache(
            directory: root.appendingPathComponent("pricing-cache"),
            fetch: { _ in .init(status: 200, data: PricingScenarios.catalog, etag: "v1") }
        )
        let archive = TranscriptPricingArchive(directory: root.appendingPathComponent("pricing-reports"))
        let service = CCUsageService(
            runtime: nil,
            pricing: pricingCache,
            pricingArchive: archive,
            environment: env,
            includeNessy: true
        )
        let day = UsageDay(date: FastISO8601.parse("2026-09-29T12:00:00Z")!, timezone: "UTC")

        // 1. Default pricing: all tgpt/* models (both in Nessy and in Claude Code!) are $0, while paid Claude model is $0.012
        let reportDefault = try await service.fetch(day: day, customPath: executable.path, mode: .allAgents, customPricing: .default)
        let claudeDefault = reportDefault.sessions.first { $0.sourceID == "claude" }!
        let nessyDefault = reportDefault.sessions.first { $0.sourceID == "nessy" }!
        // PricingScenarios.model: 1000 * 2e-6 + 1000 * 10e-6 = $0.012; tgpt/claude-gateway-1 = $0
        try requireNessy(abs(claudeDefault.usage.cost - 0.012) < 1e-8 && claudeDefault.usage.costIsIncomplete != true,
                         "Claude session with tgpt model should cost $0.012 complete, got \(claudeDefault.usage)")
        try requireNessy(nessyDefault.usage.total == 32_000 && nessyDefault.usage.cost == 0 && nessyDefault.usage.costIsIncomplete != true,
                         "Nessy session should have 32,000 tokens and $0 complete cost, got \(nessyDefault.usage)")

        // Reconcile Nessy chat transcript against CCUsageService report
        let nessyChat = try await TranscriptService(home: root, environment: env).load(session: nessyDefault)
        let pricedNessyChat = try await TranscriptCostService(runtime: nil, archive: archive)
            .price(nessyChat, source: "nessy", customPath: executable.path, pricingKey: reportDefault.pricingKey, timezone: "UTC")
        let defaultSummary = TranscriptUsageSummary(transcript: pricedNessyChat, day: day, policy: .init())
        try requireNessy(defaultSummary.reconciles(with: nessyDefault.usage, transcript: pricedNessyChat),
                         "Default $0 Nessy chat did not reconcile with report")

        // 2. Custom pricing override on tgpt* ($1/1M input, $4/1M output, $0.2/1M cache read, $2/1M thoughts)
        var customPolicy = CustomPricingPolicy.default
        customPolicy.prefixOverrides["tgpt"] = CustomModelTariff(
            inputPerMillion: 1.0,
            outputPerMillion: 4.0,
            cacheReadPerMillion: 0.2,
            cacheWritePerMillion: 0,
            thoughtsPerMillion: 2.0,
            isUserModified: true
        )
        let reportCustom = try await service.fetch(day: day, customPath: executable.path, mode: .allAgents, customPricing: customPolicy)
        let nessyCustom = reportCustom.sessions.first { $0.sourceID == "nessy" }!
        // Nessy uncached input = (15000 + 8000) = 23000 * 1e-6 = 0.023
        // cache read = (5000 + 2000) = 7000 * 0.2e-6 = 0.0014
        // output = (1000 + 500) = 1500 * 4e-6 = 0.006
        // thoughts = 500 * 2e-6 = 0.001 -> total = $0.0314
        try requireNessy(abs(nessyCustom.usage.cost - 0.0314) < 1e-8 && nessyCustom.usage.costIsIncomplete != true,
                         "Custom tgpt* Nessy cost expected $0.0314, got \(nessyCustom.usage.cost)")
        let pricedCustomChat = try await TranscriptCostService(runtime: nil, archive: archive)
            .price(nessyChat, source: "nessy", customPath: executable.path, pricingKey: reportCustom.pricingKey, timezone: "UTC")
        let customSummary = TranscriptUsageSummary(transcript: pricedCustomChat, day: day, policy: .init())
        try requireNessy(customSummary.reconciles(with: nessyCustom.usage, transcript: pricedCustomChat),
                         "Custom-priced Nessy chat did not reconcile with report")
        print("  nessy + all-agents: \(nessyDefault.usage.total) tokens, default $\(nessyDefault.usage.cost), custom $\(nessyCustom.usage.cost), Claude+tgpt $\(claudeDefault.usage.cost) (chat reconciled)")
    }
}
