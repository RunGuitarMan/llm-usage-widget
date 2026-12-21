import Foundation
import CoreFoundation

/// Billing requests and visible events are different units. A request owns its
/// usage once, even when its text, reasoning and parallel calls occupy many rows.
struct TranscriptRequest: Identifiable, Sendable {
    var id: String
    var model: String
    var timestamp: Date?
    var eventIDs: [String]
    var billing: TranscriptBilling
    var usage: TokenUsage
    var reasoning: Int64 = 0
    var effort: String? = nil
    var isReplay = false
    var isSidechain = false
    var priced = false
    var sequence = 0
    var accountingModel: String?
    var userEventID: String?
    var accountingIntervalStart: Date?
    var accountingIntervalEnd: Date?
    var telemetryIdentity: TranscriptTelemetryIdentity?
    var telemetryRecovery: String?
    var telemetryOriginalTokens: [String: Int64]?
    /// Claude Code 2.1.x writes subagent fragments with a four-field all-zero
    /// placeholder and often never appends the final counters. Such a request
    /// is unknown, not free, until a session total or telemetry accounts for it.
    var countersUnknown = false
    /// A validated cumulative session total already includes this request.
    var snapshotCovered = false
    /// Supplemental remainder of one snapshot segment: Claude's cost delta and
    /// the requests it shares with the transcript. Used to recover the TTL split.
    var snapshotCost: Double?
    var snapshotCoveredIDs: [String] = []
    var snapshotAllSegmentIDs: [String] = []
    var coverageSegmentIndex: Int? = nil
    var isDistributedSupplemental = false
    var supplementalSpanStart: Date? = nil
    var supplementalSpanEnd: Date? = nil
    var isSupplemental: Bool { accountingIntervalStart != nil }
    func belongs(to day: UsageDay) -> Bool {
        guard let date = timestamp, date >= day.date && date < day.end else { return false }
        return accountingIntervalStart.map { $0 >= day.date } ?? true
    }
    var modelForAccounting: String { accountingModel ?? model }
    var anchorID: String? { eventIDs.first }
}

struct TranscriptBilling: Equatable, Sendable {
    var tokens: [String: Int64]
    var speed: String?
    var cacheCreation: [String: Int64] = [:]
}

enum TranscriptScope: String, CaseIterable, Identifiable {
    case day, session
    var id: String { rawValue }
    var title: String { self == .day ? L10n.text("Выбранный день") : L10n.text("Вся сессия") }
}

struct TranscriptToolSummary: Identifiable, Sendable {
    var id: String
    var count = 0
    var eventIDs: [String] = []
    var requestIDs: Set<String> = []
    var usage = TokenUsage.zero
}

struct TranscriptUsageSummary: Sendable {
    var requests: [TranscriptRequest]
    var expensiveRequests: [TranscriptRequest] = []
    var reported = TokenUsage.zero
    var included = TokenUsage.zero
    var backgroundUsage = TokenUsage.zero
    var hasDistributedBackground = false
    var totalReasoningTokens: Int64 = 0
    var includedReasoningTokens: Int64 = 0
    var tools: [TranscriptToolSummary] = []
    var toolWaste = TranscriptToolWasteSummary()
    var unknownDates = 0
    var selectedDay: UsageDay?

    init(transcript rawTranscript: SessionTranscript, day: UsageDay?, policy: ModelExclusionPolicy) {
        self.selectedDay = day
        let transcript = day.map { ClaudeSessionAccounting.distributed(rawTranscript, timezone: $0.timezone) } ?? rawTranscript
        unknownDates = transcript.requests.filter { $0.timestamp == nil && !$0.isReplay }.count
        requests = transcript.requests.filter { request in
            guard !request.isReplay else { return false }
            guard let day else { return true }
            return request.belongs(to: day)
        }
        if let day {
            unknownDates += transcript.requests.filter { $0.isSupplemental && !$0.belongs(to: day)
                && ($0.accountingIntervalStart ?? .distantFuture) < day.end
                && ($0.accountingIntervalEnd ?? .distantPast) >= day.date }.count
        }
        for request in requests {
            reported = reported + request.usage
            if request.isSupplemental {
                backgroundUsage = backgroundUsage + request.usage
                if request.isDistributedSupplemental { hasDistributedBackground = true }
            }
            totalReasoningTokens += request.reasoning
            if policy.includes(request.modelForAccounting) {
                included = included + request.usage
                includedReasoningTokens += request.reasoning
            }
        }
        expensiveRequests = requests.sorted {
            if ($0.usage.costIsIncomplete == true) != ($1.usage.costIsIncomplete == true) { return $0.usage.costIsIncomplete != true }
            return $0.usage.cost == $1.usage.cost ? $0.sequence < $1.sequence : $0.usage.cost > $1.usage.cost
        }
        let byID = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0) })
        var groups: [String: TranscriptToolSummary] = [:]
        var toolCalls = Set<String>()
        for event in transcript.events where event.kind == .tool && !event.isToolResultOnly {
            let linked = event.requestIDs.compactMap { byID[$0] }
            if let day, linked.isEmpty, event.timestamp.map({ $0 >= day.date && $0 < day.end }) != true { continue }
            if !event.requestIDs.isEmpty && linked.isEmpty { continue }
            if let callID = event.callID,
               !toolCalls.insert(callID + "|" + event.requestIDs.sorted().joined(separator: "|")).inserted { continue }
            var name = event.title
            if ["skill", "skills"].contains(event.title.lowercased()),
               let data = event.input.data(using: .utf8),
               let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let skill = (input["skill"] ?? input["name"]) as? String, !skill.isEmpty {
                name += ": " + skill
            }
            var group = groups[name] ?? .init(id: name)
            group.count += 1
            group.eventIDs.append(event.id)
            if linked.isEmpty { group.usage.costIsIncomplete = true }
            for request in linked where group.requestIDs.insert(request.id).inserted {
                group.usage = group.usage + request.usage
            }
            groups[name] = group
        }
        tools = groups.values.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
        toolWaste = TranscriptToolDiagnostics.summarize(transcript: transcript, requests: requests, day: day)
    }

    func reconciles(with expected: TokenUsage, transcript: SessionTranscript) -> Bool {
        let isUncertain = selectedDay.map { transcript.usageIsUncertain(on: $0) } ?? transcript.usageUncertain
        return !transcript.imported && !isUncertain && unknownDates == 0
            && reported.costIsIncomplete != true && expected.costIsIncomplete != true
            && TokenCategory.allCases.allSatisfy { reported.value(for: $0) == expected.value(for: $0) }
            && abs(reported.cost - expected.cost) <= max(0.000001, abs(expected.cost) * 1e-9)
    }
}

struct TranscriptUserAttribution {
    private var users: [UUID: String] = [:]
    private var currentUser: String?
    private var origin: String?
    private var turn: String?
    private var turnUsers: [String: String] = [:]
    private var awaitingTurn = false
    private(set) var owners: [UUID: String] = [:]

    init(events: [TranscriptEvent]) {
        for event in events where event.kind == .user {
            // Codex's two streams describe one visible message. Only its first
            // occurrence starts a new attribution boundary.
            if let record = event.records.min(by: { $0.sequence < $1.sequence }) { users[record.id] = event.id }
        }
    }

    mutating func observe(_ record: TranscriptRecord, root: [String: Any], source: String) {
        if origin != record.origin {
            currentUser = nil; turn = nil; turnUsers = [:]; awaitingTurn = false
            origin = record.origin
        }
        let payload = TranscriptJSON.object(root["payload"])
        let type = root["type"] as? String
        let eventType = type == "event_msg" ? payload["type"] as? String : nil
        let turnID = payload["turn_id"] as? String
        if source == "codex", let turnID, turnID != turn,
           type == "turn_context" || eventType == "task_started" {
            currentUser = turnUsers[turnID] ?? (awaitingTurn ? currentUser : nil)
            turn = turnID
            if let currentUser { turnUsers[turnID] = currentUser }
            awaitingTurn = false
        }
        if let user = users[record.id] {
            currentUser = user
            awaitingTurn = true
            if let turn, turnUsers[turn] == nil { turnUsers[turn] = user }
        } else if type == "turn_context"
                    || (eventType == "token_count" && (turnID == nil || turnID.flatMap { turnUsers[$0] } == currentUser))
                    || payload["role"] as? String == "assistant"
                    || ["function_call", "custom_tool_call", "reasoning"].contains(payload["type"] as? String ?? "") {
            if let turn, let currentUser, turnID == nil || type == "turn_context" { turnUsers[turn] = currentUser }
            awaitingTurn = false
        }
        let owner: String?
        if source == "codex", let turnID { owner = turnUsers[turnID] }
        else { owner = currentUser }
        if let owner { owners[record.id] = owner }
        if source == "codex", ["task_complete", "turn_aborted"].contains(eventType ?? ""),
           turnID == nil || turnID == turn {
            currentUser = nil; turn = nil; awaitingTurn = false
        }
    }
}

enum TranscriptUsageParser {
    static let supportedSources: Set<String> = ["claude", "codex", "gemini", "nessy"]
    static let maximumRequests = 50_000

    private struct CodexTurn {
        var model = ""
        var speed: String?
        var effort: String?
        var pending: [String] = []
    }

    static func records(_ transcript: SessionTranscript) -> [TranscriptRecord] {
        var seen = Set<UUID>()
        return transcript.events.flatMap(\.records).filter { seen.insert($0.id).inserted }
            .sorted { $0.sequence < $1.sequence }
    }

    static func parentID(_ transcript: SessionTranscript) -> String? {
        for record in records(transcript).prefix(8) {
            let root = record.parsedObject
            guard root["type"] as? String == "session_meta" else { continue }
            let payload = TranscriptJSON.object(root["payload"])
            let spawn = TranscriptJSON.object(TranscriptJSON.object(TranscriptJSON.object(payload["source"])["subagent"])["thread_spawn"])
            return (payload["forked_from_id"] ?? spawn["parent_thread_id"]) as? String
        }
        return nil
    }

    static func annotate(_ original: SessionTranscript, source: String, parent: SessionTranscript? = nil) throws -> SessionTranscript {
        var transcript = original
        guard supportedSources.contains(source) else { return transcript }
        transcript.usageSupported = true
        transcript.requests = []
        transcript.events.removeAll(where: \.isUsageOnly)
        for index in transcript.events.indices { transcript.events[index].requestIDs = [] }
        var references: [UUID: [String]] = [:]
        for event in transcript.events where event.kind == .assistant || event.kind == .thinking || (event.kind == .tool && !event.isToolResultOnly) {
            for record in event.records where (event.kind != .tool && source != "codex") || event.records.first?.id == record.id {
                references[record.id, default: []].append(event.id)
            }
        }
        var indexes: [String: Int] = [:]
        var userAttribution = TranscriptUserAttribution(events: transcript.events)
        var claudeIdentity = ClaudeResponseIdentity()
        var sidechainIndexes: [String: Int] = [:]
        let sourceRecords = records(original)
        var model = ""
        var speed: String?
        var activeEffort: String?
        var currentTurn: String?
        var turns: [String: CodexTurn] = [:]
        var legacyTurn = CodexTurn()
        var eventOwners: [String: String] = [:]
        // Codex's cumulative counter is thread-wide, while response ownership
        // and the model/tier used to price it belong to an individual turn.
        var previous: [String: Int64]?
        var nessyPendingEvents: [String] = []
        var nessyUnlinkedRequestIndexes: [Int] = []
        var nessySeenKeys = Set<String>()
        var nessyEventsByUUID: [String: [String]] = [:]
        var nessyEventsByParentUUID: [String: [String]] = [:]
        if source == "nessy" {
            for rec in sourceRecords {
                let visible = references[rec.id] ?? []
                guard !visible.isEmpty else { continue }
                let obj = rec.parsedObject
                if let uuid = (obj["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !uuid.isEmpty {
                    nessyEventsByUUID[uuid, default: []].append(contentsOf: visible)
                }
                if let parent = (obj["parentUuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
                    nessyEventsByParentUUID[parent, default: []].append(contentsOf: visible)
                }
            }
        }
        var serial = 0
        var sequence = 0
        func append(model: String, date: Date?, events: [String], billing: TranscriptBilling,
                    usage: TokenUsage, reasoning: Int64 = 0, effort: String? = nil, key: String?, sidechain: Bool = false, replayKey: String? = nil, preferLatest: Bool = false, telemetryIdentity: TranscriptTelemetryIdentity? = nil, unknown: Bool = false) {
            var seen = Set<String>()
            let ids = events.filter { seen.insert($0).inserted }
            let replayIndex = replayKey.flatMap { sidechainIndexes[$0] }.flatMap { index in
                sidechain || transcript.requests[index].isSidechain ? index : nil
            }
            if let index = key.flatMap({ indexes[$0] }) ?? replayIndex {
                let old = transcript.requests[index]
                var seen = Set<String>()
                let allIDs = (old.eventIDs + ids).filter { seen.insert($0).inserted }
                let mergedReasoning = max(old.reasoning, reasoning)
                let mergedEffort = effort ?? old.effort
                // A placeholder never replaces known counters; known counters,
                // including a real zero, always replace a placeholder.
                let replaces: Bool
                if unknown != old.countersUnknown { replaces = !unknown }
                else {
                    replaces = source == "gemini" || (old.isSidechain && !sidechain) || (old.isSidechain == sidechain &&
                        (usage.total > old.usage.total || (usage.total == old.usage.total && (preferLatest || (old.billing.speed == nil && billing.speed != nil)))))
                }
                if replaces {
                    transcript.requests[index] = .init(id: old.id, model: model, timestamp: date, eventIDs: allIDs,
                        billing: billing, usage: usage, reasoning: mergedReasoning, effort: mergedEffort, isSidechain: sidechain, sequence: old.sequence, telemetryIdentity: telemetryIdentity,
                        countersUnknown: unknown)
                } else {
                    transcript.requests[index].eventIDs = allIDs
                    transcript.requests[index].reasoning = mergedReasoning
                    if transcript.requests[index].effort == nil { transcript.requests[index].effort = mergedEffort }
                }
                if let key { indexes[key] = index }
                return
            }
            serial += 1
            if let key { indexes[key] = transcript.requests.count }
            if let replayKey { sidechainIndexes[replayKey] = transcript.requests.count }
            transcript.requests.append(.init(id: "request-\(serial)", model: model, timestamp: date,
                eventIDs: ids, billing: billing, usage: usage, reasoning: reasoning, effort: effort, isSidechain: sidechain, sequence: sequence, telemetryIdentity: telemetryIdentity,
                countersUnknown: unknown))
        }
        for record in sourceRecords {
            try Task.checkCancellation()
            sequence = record.sequence
            let root = record.parsedObject
            let claudeKey = source == "claude" ? claudeIdentity.observe(root, record: record) : nil
            userAttribution.observe(record, root: root, source: source)
            let date = TranscriptJSON.date(root["timestamp"] ?? root["created_at"])
            let events = references[record.id] ?? []
            if source == "claude" {
                let nested = TranscriptJSON.object(root["message"])
                let message = nested.isEmpty ? root : nested
                guard message["role"] as? String == "assistant" || root["type"] as? String == "assistant",
                      let raw = message["usage"] as? [String: Any] else { continue }
                let model = message["model"] as? String ?? ""
                guard model != "<synthetic>", root["isApiErrorMessage"] as? Bool != true else { continue }
                guard var tokens = numbers(raw, keys: ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]),
                      let cache = numbers(TranscriptJSON.object(raw["cache_creation"]), keys: ["ephemeral_5m_input_tokens", "ephemeral_1h_input_tokens"]) else {
                    transcript.markUsageUncertain(at: date); continue
                }
                let aggregate = tokens["cache_creation_input_tokens", default: 0]
                let split = cache.values.reduce(0, +)
                if aggregate > 0, raw["cache_creation"] != nil, split == 0 {
                    let notice = L10n.text("Для записи кэша без разбивки TTL применена ставка 5 минут.")
                    if !transcript.notices.contains(notice) { transcript.notices.append(notice) }
                } else if aggregate > 0, split > 0, aggregate != split { transcript.markUsageUncertain(at: date) }
                if split > 0 { tokens["cache_creation_input_tokens"] = split }
                let usage = TokenUsage(input: tokens["input_tokens", default: 0], output: tokens["output_tokens", default: 0],
                    cacheCreate: tokens["cache_creation_input_tokens", default: 0], cacheRead: tokens["cache_read_input_tokens", default: 0], costIsIncomplete: true)
                let details = TranscriptJSON.object(raw["output_tokens_details"])
                let thinkingTokens = (details["thinking_tokens"] ?? raw["thinking_tokens"]).flatMap(number) ?? 0
                let effort = TranscriptEffort.extract(from: message, outer: root, model: model)
                let messageID = message["id"] as? String
                let requestID = root["requestId"] as? String
                let key = claudeKey
                append(model: model, date: date, events: events,
                       billing: .init(tokens: tokens, speed: raw["speed"] as? String, cacheCreation: cache), usage: usage,
                       reasoning: thinkingTokens, effort: effort,
                       key: key, sidechain: root["isSidechain"] as? Bool == true,
                       replayKey: messageID.map { $0 + "|" + (requestID == nil ? "requestless" : String(describing: root["timestamp"] ?? "")) },
                       preferLatest: requestID == nil, telemetryIdentity: .init(sessionID: ClaudeTelemetrySanitizer.session(root["sessionId"]), requestID: ClaudeTelemetrySanitizer.identifier(requestID), clientRequestID: ClaudeTelemetrySanitizer.identifier(root["clientRequestId"] ?? root["client_request_id"])),
                       unknown: isPlaceholder(raw, message: message))
                // Advisor iterations are separate billable model calls, not replacements for the main answer.
                for (index, iteration) in (raw["iterations"] as? [[String: Any]] ?? []).enumerated()
                    where iteration["type"] as? String == "advisor_message" {
                    guard let tokens = numbers(iteration, keys: ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]),
                          let advisor = iteration["model"] as? String else { transcript.markUsageUncertain(at: date); continue }
                    append(model: advisor, date: date, events: events,
                        billing: .init(tokens: tokens), usage: .init(input: tokens["input_tokens", default: 0], output: tokens["output_tokens", default: 0],
                            cacheCreate: tokens["cache_creation_input_tokens", default: 0], cacheRead: tokens["cache_read_input_tokens", default: 0], costIsIncomplete: true),
                        key: key.map { $0 + "|advisor-\(index)" })
                }
            } else if source == "codex" {
                let payload = TranscriptJSON.object(root["payload"])
                let type = root["type"] as? String ?? ""
                let eventType = type == "event_msg" ? payload["type"] as? String : nil
                let explicitTurn = payload["turn_id"] as? String
                if let explicitTurn, type == "turn_context" || eventType == "task_started" {
                    if turns[explicitTurn] == nil { turns[explicitTurn] = .init(model: model, speed: speed, effort: activeEffort) }
                    currentTurn = explicitTurn
                }
                let turnID = explicitTurn ?? currentTurn
                // An unknown explicit turn must not inherit the active turn's
                // model, tier or response events.
                var turn = turnID.flatMap { turns[$0] } ?? (turnID == nil ? legacyTurn : CodexTurn())
                defer {
                    if let turnID { turns[turnID] = turn } else { legacyTurn = turn }
                    if ["task_complete", "turn_aborted"].contains(eventType ?? ""), turnID == currentTurn {
                        currentTurn = nil
                    }
                }
                if type == "turn_context" || payload["type"] as? String == "thread_settings_applied" {
                    let settings = TranscriptJSON.object(payload["thread_settings"])
                    if let value = (settings["model"] ?? payload["model"]) as? String { turn.model = value }
                    if let value = (settings["service_tier"] ?? payload["service_tier"]) as? String { turn.speed = value }
                    let rawEffort = (settings["effort"] ?? settings["reasoning_effort"]
                        ?? payload["effort"] ?? payload["reasoning_effort"]
                        ?? TranscriptJSON.object(payload["reasoning"])["effort"]) as? String
                    if let normalized = TranscriptEffort.normalize(rawEffort) ?? TranscriptEffort.fromModel(turn.model) {
                        turn.effort = normalized
                    }
                    if turnID == currentTurn { model = turn.model; speed = turn.speed; activeEffort = turn.effort }
                }
                if turnID == nil, payload["type"] as? String == "user_message" || payload["role"] as? String == "user" {
                    turn.pending.removeAll()
                }
                for event in events { eventOwners[event] = userAttribution.owners[record.id] }
                turn.pending += events.filter { !turn.pending.contains($0) }
                guard type == "event_msg", payload["type"] as? String == "token_count" else { continue }
                let info = TranscriptJSON.object(payload["info"])
                let keys = ["input_tokens", "cached_input_tokens", "cache_creation_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]
                let totals = (info["total_token_usage"] as? [String: Any]).flatMap(codexTokens)
                let last = (info["last_token_usage"] as? [String: Any]).flatMap(codexTokens)
                if totals == nil && last == nil {
                    if !info.isEmpty { transcript.usageUncertain = true }
                    continue
                }
                defer { if let totals { previous = totals } }
                if let totals, totals == previous { continue }
                var tokens = last ?? totals!
                if last == nil { for key in keys { tokens[key] = max(0, tokens[key, default: 0] - (previous?[key] ?? 0)) } }
                let input = tokens["input_tokens", default: 0]
                let cached = min(input, tokens["cached_input_tokens", default: 0])
                let create = min(input - cached, tokens["cache_creation_tokens", default: 0])
                tokens["cached_input_tokens"] = cached
                tokens["cache_creation_tokens"] = create
                let output = tokens["output_tokens", default: 0]
                guard input + output > 0 else { continue }
                let usage = TokenUsage(input: input - cached - create, output: output, cacheCreate: create, cacheRead: cached,
                    additional: max(0, tokens["total_tokens", default: input + output] - input - output), costIsIncomplete: true)
                let recordedModel = (payload["model"] ?? info["model"]) as? String ?? turn.model
                // A prompt can precede its turn_context in older logs. Preserve
                // the previous turn's pending reply until its own counter arrives.
                let owner = userAttribution.owners[record.id]
                let pending = turn.pending.filter { owner == nil || eventOwners[$0] == owner }
                let turnEffort = TranscriptEffort.normalize((payload["effort"] ?? info["effort"]) as? String)
                    ?? turn.effort
                    ?? TranscriptEffort.fromModel(recordedModel)
                append(model: recordedModel, date: date, events: pending, billing: .init(tokens: tokens, speed: turn.speed),
                       usage: usage, reasoning: tokens["reasoning_output_tokens", default: 0], effort: turnEffort, key: nil)
                let consumed = Set(pending)
                turn.pending.removeAll { consumed.contains($0) }
            } else if source == "gemini" {
                guard root["type"] as? String == "gemini", let raw = root["tokens"] as? [String: Any] else { continue }
                let aliases = ["input": ["input", "prompt", "input_tokens", "prompt_tokens"], "output": ["output", "candidates", "output_tokens", "candidates_tokens"],
                    "cached": ["cached", "cached_tokens"], "thoughts": ["thoughts", "reasoning", "thoughts_tokens", "reasoning_tokens"],
                    "tool": ["tool", "tool_tokens"], "total": ["total", "total_tokens"]]
                var tokens: [String: Int64] = [:]
                var valid = true
                for (key, names) in aliases {
                    if let value = names.compactMap({ raw[$0] }).first {
                        if let number = number(value) { tokens[key] = number } else { valid = false }
                    }
                }
                guard valid else { transcript.usageUncertain = true; continue }
                let cached = tokens["cached", default: 0], output = tokens["output", default: 0], thoughts = tokens["thoughts", default: 0]
                let tool = tokens["tool", default: 0]
                var input = tokens["input", default: 0]
                if cached > 0 && tokens["total"] == input + tool + output + thoughts { input -= min(input, cached) }
                input += tool
                let geminiModel = root["model"] as? String ?? ""
                let geminiEffort = TranscriptEffort.extract(from: root, outer: root, model: geminiModel)
                append(model: geminiModel, date: date, events: events, billing: .init(tokens: tokens),
                       usage: .init(input: input, output: output, cacheRead: cached,
                            additional: max(thoughts, tokens["total", default: input + output + cached + thoughts] - input - output - cached), costIsIncomplete: true),
                       reasoning: thoughts, effort: geminiEffort, key: (root["id"] as? String).map { "gemini|" + $0 })
            } else if source == "nessy" {
                let type = root["type"] as? String ?? ""
                if type == "user" {
                    nessyPendingEvents.removeAll()
                    nessyUnlinkedRequestIndexes.removeAll()
                    continue
                }
                if !events.isEmpty {
                    if let waitingIndex = nessyUnlinkedRequestIndexes.first {
                        nessyUnlinkedRequestIndexes.removeFirst()
                        var seen = Set<String>()
                        transcript.requests[waitingIndex].eventIDs = (transcript.requests[waitingIndex].eventIDs + events)
                            .filter { seen.insert($0).inserted }
                    } else {
                        for id in events where !nessyPendingEvents.contains(id) {
                            nessyPendingEvents.append(id)
                        }
                    }
                }
                // Strictly count `system` / `ui_telemetry` / `nessy.api_response` (and legacy `nessy-cli.api_response`) with `status_code == 200`.
                // `assistant.usageMetadata` duplicates these counters and must never be summed.
                guard type == "system",
                      root["subtype"] as? String == "ui_telemetry",
                      let systemPayload = root["systemPayload"] as? [String: Any],
                      let uiEvent = systemPayload["uiEvent"] as? [String: Any],
                      NessyUsageService.isAPIResponseEvent(uiEvent["event.name"] as? String) else { continue }
                guard NessyUsageService.isHTTP200(uiEvent["status_code"]) else { continue }
                let callDate = (uiEvent["event.timestamp"] as? String).flatMap(FastISO8601.parse) ?? date
                guard let rawInput = uiEvent["input_token_count"].flatMap(number),
                      let output = uiEvent["output_token_count"].flatMap(number) else {
                    transcript.markUsageUncertain(at: callDate); continue
                }
                var rawCached: Int64 = 0
                if let val = uiEvent["cached_content_token_count"], !(val is NSNull) {
                    guard let parsed = number(val) else { transcript.markUsageUncertain(at: callDate); continue }
                    rawCached = parsed
                }
                var thoughts: Int64 = 0
                if let val = uiEvent["thoughts_token_count"], !(val is NSNull) {
                    guard let parsed = number(val) else { transcript.markUsageUncertain(at: callDate); continue }
                    thoughts = parsed
                }
                var rawTotal: Int64?
                if let val = uiEvent["total_token_count"], !(val is NSNull) {
                    guard let parsed = number(val) else { transcript.markUsageUncertain(at: callDate); continue }
                    rawTotal = parsed
                }
                let cached = min(rawInput, rawCached)
                let uncachedInput = rawInput - cached
                let extraThoughts = max(thoughts, rawTotal.map { max(0, $0 - uncachedInput - cached - output) } ?? thoughts)
                guard uncachedInput + cached + output + extraThoughts > 0 else { continue }

                let rawModel = (uiEvent["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let nessyModel = rawModel.isEmpty ? "unknown" : rawModel
                let responseID = (uiEvent["response_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let uuid = (root["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let parentUUID = (root["parentUuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let dedupKey: String? = !responseID.isEmpty ? "nessy|r:" + responseID : (!uuid.isEmpty ? "nessy|u:" + uuid : nil)
                if let dedupKey, !nessySeenKeys.insert(dedupKey).inserted { continue }

                let subagentName = (uiEvent["subagent_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let isSubagent = !subagentName.isEmpty
                var linkedEvents: [String] = []
                if !isSubagent {
                    if !parentUUID.isEmpty, let direct = nessyEventsByUUID[parentUUID], !direct.isEmpty {
                        linkedEvents = direct
                        nessyPendingEvents.removeAll { direct.contains($0) }
                    } else if !uuid.isEmpty, let child = nessyEventsByParentUUID[uuid], !child.isEmpty {
                        linkedEvents = child
                        nessyPendingEvents.removeAll { child.contains($0) }
                    } else if !nessyPendingEvents.isEmpty {
                        linkedEvents = nessyPendingEvents
                        nessyPendingEvents.removeAll()
                    }
                }
                let billingTokens: [String: Int64] = [
                    "input": uncachedInput,
                    "cached": cached,
                    "output": output,
                    "thoughts": extraThoughts,
                    "total": uncachedInput + cached + output + extraThoughts
                ]
                let nessyEffort = TranscriptEffort.extract(from: uiEvent, outer: root, model: nessyModel)
                let beforeCount = transcript.requests.count
                append(
                    model: nessyModel,
                    date: callDate,
                    events: linkedEvents,
                    billing: .init(tokens: billingTokens),
                    usage: .init(input: uncachedInput, output: output, cacheRead: cached, additional: extraThoughts, costIsIncomplete: true),
                    reasoning: extraThoughts,
                    effort: nessyEffort,
                    key: nil,
                    sidechain: isSubagent
                )
                if !isSubagent && linkedEvents.isEmpty && transcript.requests.count > beforeCount {
                    nessyUnlinkedRequestIndexes.append(transcript.requests.count - 1)
                }
            }
            guard transcript.requests.count <= maximumRequests else { throw UsageError.outputTooLarge }
        }
        if source == "codex", parentID(original) != nil {
            let metadata = sourceRecords.first { $0.parsedObject["type"] as? String == "session_meta" }
            if let parent, let forkTime = metadata.flatMap({ TranscriptJSON.date($0.parsedObject["timestamp"]) }) {
                let parentUsage = try annotate(parent, source: source)
                let childEvidence = replayEvidence(transcript, records: sourceRecords)
                let parentEvidence = replayEvidence(parentUsage, records: records(parent))
                var matched = 0
                for (child, ancestor) in zip(transcript.requests, parentUsage.requests) {
                    guard let date = child.timestamp, date <= forkTime, date == ancestor.timestamp,
                          child.model == ancestor.model, child.billing == ancestor.billing,
                          let evidence = childEvidence[child.id], !evidence.isEmpty,
                          evidence == parentEvidence[ancestor.id] else { break }
                    transcript.requests[matched].isReplay = true
                    matched += 1
                }
                if matched == 0 { transcript.usageUncertain = true }
            } else { transcript.usageUncertain = true }
            if transcript.usageUncertain { transcript.notices.append(L10n.text("Не удалось подтвердить границу перенесённой истории. Сверка расходов неполная.")) }
        }
        var eventIndex = Dictionary(uniqueKeysWithValues: transcript.events.enumerated().map { ($0.element.id, $0.offset) })
        let recordsBySequence = sourceRecords.reduce(into: [Int: TranscriptRecord]()) { $0[$1.sequence] = $1 }
        for index in transcript.requests.indices {
            // Use the response's first record, not a later usage counter or tool
            // result that may arrive after the next user message.
            let firstEvent = transcript.requests[index].eventIDs.first.flatMap { eventIndex[$0] }
            let firstRecord = firstEvent.flatMap { transcript.events[$0].records.min { $0.sequence < $1.sequence } }
                ?? recordsBySequence[transcript.requests[index].sequence]
            transcript.requests[index].userEventID = firstRecord.flatMap { userAttribution.owners[$0.id] }
            if source == "claude", transcript.requests[index].billing.speed == "fast" {
                transcript.requests[index].accountingModel = transcript.requests[index].model + "-fast"
            }
            if transcript.requests[index].eventIDs.isEmpty {
                let request = transcript.requests[index]
                var event = TranscriptEvent(id: request.id, kind: .assistant, title: L10n.text("Обращение к модели"),
                                            timestamp: request.timestamp, model: request.model, effort: request.effort)
                event.isUsageOnly = true
                if let record = recordsBySequence[request.sequence] { event.attach(record) }
                eventIndex[event.id] = transcript.events.count
                transcript.events.append(event)
                transcript.requests[index].eventIDs = [event.id]
            }
            let request = transcript.requests[index]
            let rows = request.eventIDs.compactMap { eventIndex[$0] }
            for row in rows {
                transcript.events[row].requestIDs.append(request.id)
                if transcript.events[row].model == nil, !request.model.isEmpty {
                    transcript.events[row].model = request.model
                }
                if transcript.events[row].effort == nil, let effort = request.effort {
                    transcript.events[row].effort = effort
                }
            }
            if !request.countersUnknown {
                let separateAdditional = (request.usage.additional ?? 0) >= request.reasoning && request.reasoning > 0
                let totalOutput = separateAdditional
                    ? request.usage.output + request.reasoning
                    : max(request.usage.output, request.reasoning)
                let thinkingRows = rows.filter { transcript.events[$0].thinking != nil }
                if thinkingRows.count == 1, let row = thinkingRows.first {
                    transcript.events[row].thinking?.applyRecordedUsage(
                        reasoningTokens: request.reasoning > 0 ? request.reasoning : nil,
                        outputTokens: totalOutput > 0 ? totalOutput : nil
                    )
                } else if thinkingRows.count > 1, request.reasoning > 0 {
                    let weights = thinkingRows.map { max(1, transcript.events[$0].thinking?.text.utf8.count ?? 0) }
                    let totalWeight = max(1, weights.reduce(0, +))
                    var remaining = request.reasoning
                    for (offset, row) in thinkingRows.enumerated() {
                        let portion: Int64
                        if offset == thinkingRows.count - 1 {
                            portion = max(0, remaining)
                        } else {
                            portion = max(0, Int64((Double(request.reasoning) * Double(weights[offset]) / Double(totalWeight)).rounded()))
                            remaining -= portion
                        }
                        transcript.events[row].thinking?.applyRecordedUsage(
                            reasoningTokens: portion > 0 ? portion : nil,
                            outputTokens: totalOutput > 0 ? totalOutput : nil
                        )
                    }
                } else if thinkingRows.isEmpty, request.reasoning > 0 {
                    if let targetRow = rows.first(where: { transcript.events[$0].kind == .thinking || transcript.events[$0].kind == .assistant })
                        ?? rows.first {
                        transcript.events[targetRow].thinking = TranscriptThinking(
                            text: "",
                            isEncrypted: true,
                            tokens: request.reasoning,
                            tokenSource: .recorded,
                            outputTokens: totalOutput > 0 ? totalOutput : nil
                        )
                    }
                }
            }
        }
        transcript.events = transcript.events.enumerated().sorted {
            let left = $0.element.records.map(\.sequence).min() ?? Int.max
            let right = $1.element.records.map(\.sequence).min() ?? Int.max
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
        return source == "claude" ? ClaudeSessionAccounting.annotate(transcript) : transcript
    }

    /// Match the actual counter and response records, not a coincidental token
    /// count. Tool results may arrive after the fork, so only the call is evidence.
    private static func replayEvidence(_ transcript: SessionTranscript, records: [TranscriptRecord]) -> [String: [String]] {
        let bySequence = Dictionary(uniqueKeysWithValues: records.map { ($0.sequence, $0) })
        let events = Dictionary(uniqueKeysWithValues: transcript.events.map { ($0.id, $0) })
        return Dictionary(uniqueKeysWithValues: transcript.requests.map { request in
            var seen = Set<UUID>()
            let evidence = ([bySequence[request.sequence]] + request.eventIDs.map { events[$0]?.records.first })
                .compactMap { $0 }.filter { seen.insert($0.id).inserted }
                .sorted { $0.sequence < $1.sequence }.map(\.text)
            return (request.id, evidence)
        })
    }

    private static func object(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }
    private static func codexTokens(_ raw: [String: Any]) -> [String: Int64]? {
        let aliases = ["input_tokens": ["input_tokens", "prompt_tokens", "input"],
                       "output_tokens": ["output_tokens", "completion_tokens", "output"],
                       "cached_input_tokens": ["cached_input_tokens", "cache_read_input_tokens", "cached_tokens"],
                       "cache_creation_tokens": ["cache_write_input_tokens", "cache_creation_input_tokens"],
                       "reasoning_output_tokens": ["reasoning_output_tokens", "reasoning_tokens"], "total_tokens": ["total_tokens"]]
        var result: [String: Int64] = [:]
        for (key, names) in aliases {
            guard let value = names.compactMap({ raw[$0] }).first else { result[key] = 0; continue }
            guard let value = number(value) else { return nil }
            result[key] = value
        }
        let input = result["input_tokens", default: 0]
        result["cached_input_tokens"] = min(input, result["cached_input_tokens", default: 0])
        result["cache_creation_tokens"] = min(input - result["cached_input_tokens", default: 0], result["cache_creation_tokens", default: 0])
        if result["total_tokens"] == 0 { result["total_tokens"] = input + result["output_tokens", default: 0] }
        return result
    }
    static func number(_ value: Any) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue <= 1_000_000_000_000,
              number.doubleValue.rounded(.down) == number.doubleValue else { return nil }
        return number.int64Value
    }
    static let placeholderUsageKeys: Set<String> = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
    /// A streamed fragment written before the API returned usage: only the four
    /// base counters, every one zero, and no stop reason. Real responses carry
    /// service tier, speed or a cache breakdown even when a counter is zero.
    static func isPlaceholder(_ raw: [String: Any], message: [String: Any]) -> Bool {
        guard !raw.isEmpty, Set(raw.keys).isSubset(of: placeholderUsageKeys), !(message["stop_reason"] is String) else { return false }
        return raw.values.allSatisfy { number($0) == 0 }
    }
    static func numbers(_ raw: [String: Any], keys: [String]) -> [String: Int64]? {
        var result: [String: Int64] = [:]
        for key in keys {
            guard let value = raw[key] else { continue }
            guard let number = number(value) else { return nil }
            result[key] = number
        }
        return result
    }
}
