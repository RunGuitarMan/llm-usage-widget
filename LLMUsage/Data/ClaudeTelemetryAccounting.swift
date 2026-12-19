import Foundation

/// One segment of a cumulative session total: calls after `start` and at or
/// before `through`. A validated segment already owns its calls. Without a
/// boundary nothing is guessed. Between `through` and the next transcript row
/// (`until`) the side of a call is unknown; with no later row the total was
/// written when the session ended and owns everything before it.
struct ClaudeAccountingCoverage: Sendable {
    enum State { case covered, billable, unknown }
    var model: String
    var through: Date?
    var until: Date? = nil
    var start: Date? = nil
    var covered = true

    static func state(_ entries: [ClaudeAccountingCoverage], model: String, date: Date) -> State {
        let relevant = entries.filter { ClaudeTelemetryReconciler.modelsAgree($0.model, model) }
        guard let last = relevant.last else { return .billable }
        for entry in relevant {
            guard let through = entry.through else { return .unknown }
            if entry.start.map({ date > $0 }) ?? true, date <= through { return entry.covered ? .covered : .billable }
        }
        guard let through = last.through, date > through else { return .unknown }
        guard let until = last.until else { return last.covered ? .covered : .billable }
        return date >= until ? .billable : .unknown
    }
}

/// Complete transcript accounting from identified, successful API calls. Prices
/// are deliberately ignored here; the existing helper prices the resulting
/// requests with the same configuration as the rest of the report.
enum ClaudeTelemetryAccounting {
    static let fields = ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]

    static func recover(_ original: SessionTranscript, sessionID: String, events: [ClaudeTelemetryEvent], day: UsageDay? = nil,
                        rates: [String: [String: Double]] = [:]) -> SessionTranscript {
        guard let sid = ClaudeTelemetrySanitizer.session(sessionID), !original.imported else { return original }
        var result = original
        let allEvents = events.filter { $0.sessionID == sid && $0.kind == .apiRequest }
        let dayRequests = original.requests.filter { request in day.map { request.belongs(to: $0) } ?? true }
        let requestIDs = Set(dayRequests.compactMap { $0.telemetryIdentity?.requestID })
        let clientIDs = Set(dayRequests.compactMap { $0.telemetryIdentity?.clientRequestID })
        let selected = allEvents.filter { event in
            guard let day else { return true }
            // Completion can arrive after midnight for a request belonging to this day.
            if event.requestID.map(requestIDs.contains) == true || event.clientRequestID.map(clientIDs.contains) == true { return true }
            return event.timestamp.map { $0 >= day.date && $0 < day.end } ?? true
        }
        // Conflicting deliveries remain conflicts even across date boundaries.
        var conflicts = TelemetrySnapshot.conflictingKeys(allEvents)
        let clients = Dictionary(grouping: allEvents.filter { $0.clientRequestID != nil }, by: { $0.clientRequestID! })
        for calls in clients.values where Set(calls.compactMap(\.requestID)).count > 1 {
            conflicts.formUnion(calls.compactMap(\.callKey))
        }
        var seen = Set<String>()
        var uncertain = false
        func flagUncertain(_ at: Date?, existing: Date? = nil) {
            uncertain = true
            if let day {
                result.markUsageUncertain(at: day.date)
            } else {
                if let existing { result.markUsageUncertain(at: existing) }
                if at != existing || existing == nil { result.markUsageUncertain(at: at) }
            }
        }
        var recovered = 0
        let models = Set(original.requests.filter { !$0.isReplay && !$0.model.isEmpty && $0.model != "<synthetic>" }.map(\.model))
        var requestIndexes: [String: [Int]] = [:], clientIndexes: [String: [Int]] = [:]
        var partialIdentityRequests: [String: [Int]] = [:]
        for (index, request) in original.requests.enumerated() where !request.isReplay && !request.isSupplemental {
            let modelKey = ClaudeTelemetryReconciler.modelKey(request.model)
            let identity = request.telemetryIdentity?.sessionID == sid ? request.telemetryIdentity : nil
            if let id = identity?.requestID { requestIndexes[id, default: []].append(index) }
            if let id = identity?.clientRequestID { clientIndexes[id, default: []].append(index) }
            if identity?.requestID == nil || identity?.clientRequestID == nil {
                partialIdentityRequests[modelKey, default: []].append(index)
            }
        }
        for event in selected.sorted(by: { $0.date == $1.date ? ($0.callKey ?? "") < ($1.callKey ?? "") : $0.date < $1.date }) {
            guard let key = event.callKey, !conflicts.contains(key) else { flagUncertain(event.timestamp); continue }
            guard seen.insert(key).inserted else { continue }
            guard let date = event.timestamp, let model = event.model,
                  ClaudeTelemetrySanitizer.model(model) != nil,
                  let input = event.input, let output = event.output, let read = event.cacheRead, let write = event.cacheWrite,
                  [input, output, read, write].allSatisfy({ $0 >= 0 && $0 <= 1_000_000_000_000 }),
                  let speed = event.speed else { flagUncertain(event.timestamp); continue }
            let tokens = Dictionary(uniqueKeysWithValues: zip(fields, [input, output, read, write]))
            let billingSpeed = speed == .fast ? "fast" : "standard"
            // Consider either identity, then require all shared identities to
            // agree. A conflicting request/client pair must not become a new call.
            let candidates = Set((event.requestID.flatMap { requestIndexes[$0] } ?? [])
                + (event.clientRequestID.flatMap { clientIndexes[$0] } ?? [])).sorted()
            guard candidates.count <= 1 else { flagUncertain(date); continue }
            let existing = candidates.first.map { result.requests[$0] }
            if let existing {
                let identity = existing.telemetryIdentity!
                guard ClaudeTelemetryReconciler.modelsAgree(model, existing.model),
                      event.requestID == nil || identity.requestID == nil || event.requestID == identity.requestID,
                      event.clientRequestID == nil || identity.clientRequestID == nil || event.clientRequestID == identity.clientRequestID,
                      existing.billing.speed == nil || existing.billing.speed == billingSpeed else { flagUncertain(date, existing: existing.timestamp); continue }
                if fields.allSatisfy({ existing.billing.tokens[$0] == tokens[$0] }),
                   existing.billing.speed == billingSpeed || (existing.billing.speed == nil && billingSpeed == "standard") { continue }
                // A zero/absent counter or a growing streamed output can be
                // completed. Contradictory positive input/cache counts cannot.
                guard fields.allSatisfy({ field in
                    let old = existing.billing.tokens[field, default: 0]
                    return old == 0 || old == tokens[field] || (field == "output_tokens" && old <= tokens[field]!)
                }) else { flagUncertain(date, existing: existing.timestamp); continue }
            }
            // A validated session total already includes its calls. Unknown
            // boundaries stay conservative and visibly incomplete.
            if let existing {
                if existing.snapshotCovered { continue }
            } else {
                switch ClaudeAccountingCoverage.state(result.claudeAccountingCoverage, model: model, date: date) {
                case .covered: continue
                case .unknown: flagUncertain(date); continue
                case .billable: break
                }
            }
            // Telemetry does not carry the cache-write TTL. Retain a proven
            // transcript split or solve it from Claude's own cost of this call;
            // never invent a 5m/1h tariff.
            var cache = existing?.billing.cacheCreation ?? [:]
            if write > 0, cache.isEmpty || cache.values.reduce(0, +) != write {
                guard billingSpeed == "standard", let cost = event.costUSD.flatMap({ Double($0) }),
                      let rate = ClaudeTelemetryReconciler.rate(for: model, in: rates),
                      let split = ClaudeCacheTTL.split(cost: cost, input: input, output: output, read: read, write: write, rates: rate)
                else { flagUncertain(date, existing: existing?.timestamp); continue }
                cache = split
            }
            if let index = candidates.first {
                if result.requests[index].telemetryOriginalTokens == nil {
                    result.requests[index].telemetryOriginalTokens = result.requests[index].billing.tokens.filter { fields.contains($0.key) }
                }
                result.requests[index].billing = .init(tokens: tokens, speed: billingSpeed, cacheCreation: cache)
                result.requests[index].usage = .init(input: input, output: output, cacheCreate: write, cacheRead: read, costIsIncomplete: true)
                result.requests[index].priced = false
                result.requests[index].countersUnknown = false
                result.requests[index].telemetryRecovery = "completed"
                result.requests[index].accountingModel = billingSpeed == "fast" ? result.requests[index].model + "-fast" : nil
                // Keep the original timestamp/day and visible message ownership.
            } else {
                let aliases = models.filter { ClaudeTelemetryReconciler.modelsAgree($0, model) }
                guard aliases.count <= 1 || aliases.contains(model) else { flagUncertain(date); continue }
                // Requestless transcript rows may already own this API call when
                // their missing identity, counters and time window are compatible.
                let modelKey = ClaudeTelemetryReconciler.modelKey(model)
                let duration = max(0, (event.durationMS ?? 0) / 1_000)
                let earliest = date.addingTimeInterval(-duration - 3_600)
                let latest = date.addingTimeInterval(3_600)
                let unidentifiable = (partialIdentityRequests[modelKey] ?? []).contains { idx in
                    let other = original.requests[idx]
                    let identity = other.telemetryIdentity?.sessionID == sid ? other.telemetryIdentity : nil
                    let lacksSharedID = event.requestID == nil ? (identity?.clientRequestID == nil)
                        : event.clientRequestID == nil ? (identity?.requestID == nil)
                        : (identity?.requestID == nil && identity?.clientRequestID == nil)
                    guard lacksSharedID else { return false }
                    if let rowDate = other.timestamp, rowDate < earliest || rowDate > latest { return false }
                    return fields.allSatisfy { field in
                        let old = other.billing.tokens[field, default: 0]
                        return old == 0 || old == tokens[field] || (field == "output_tokens" && old <= tokens[field]!)
                    }
                }
                guard !unidentifiable, result.requests.count < TranscriptUsageParser.maximumRequests else { flagUncertain(date); continue }
                let tariffModel = aliases.contains(model) ? model : aliases.first ?? model
                let index = result.requests.count
                if let id = event.requestID { requestIndexes[id, default: []].append(index) }
                if let id = event.clientRequestID { clientIndexes[id, default: []].append(index) }
                result.requests.append(.init(id: "request-telemetry-" + TelemetryJSON.hash(Data((sid + ":" + key).utf8)),
                    model: tariffModel, timestamp: date, eventIDs: [], billing: .init(tokens: tokens, speed: billingSpeed, cacheCreation: cache),
                    usage: .init(input: input, output: output, cacheCreate: write, cacheRead: read, costIsIncomplete: true),
                    sequence: result.requests.count + 1,
                    accountingModel: billingSpeed == "fast" ? tariffModel + "-fast" : nil,
                    telemetryIdentity: .init(sessionID: sid, requestID: event.requestID, clientRequestID: event.clientRequestID),
                    telemetryRecovery: "added"))
            }
            recovered += 1
        }
        if uncertain {
            let notice = L10n.text("Часть API-расходов нельзя однозначно восстановить из телеметрии. Итог может быть неполным.")
            if !result.notices.contains(notice) { result.notices.append(notice) }
        }
        if recovered > 0 {
            let notice = L10n.text("Недостающие API-расходы восстановлены по локальной телеметрии и рассчитаны по тарифам отчёта.")
            if !result.notices.contains(notice) { result.notices.append(notice) }
        }
        return result
    }
}
