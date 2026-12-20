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
    var segmentIndex: Int? = nil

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

    static func coveredSegmentIndex(_ entries: [ClaudeAccountingCoverage], model: String, date: Date) -> Int? {
        let relevant = entries.filter { ClaudeTelemetryReconciler.modelsAgree($0.model, model) }
        guard let last = relevant.last else { return nil }
        for entry in relevant {
            guard let through = entry.through else { return nil }
            if entry.start.map({ date > $0 }) ?? true, date <= through {
                return entry.covered ? entry.segmentIndex : nil
            }
        }
        guard let through = last.through, date > through else { return nil }
        if last.until == nil { return last.covered ? last.segmentIndex : nil }
        return nil
    }
}

/// Complete transcript accounting from identified, successful API calls. Prices
/// are deliberately ignored here; the existing helper prices the resulting
/// requests with the same configuration as the rest of the report.
enum ClaudeTelemetryAccounting {
    static let fields = ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]

    /// Claude Code <= 2.1.332 OTel `api_request` records did not include `request_id`.
    private static func isLegacyRequestlessTelemetryVersion(_ version: String?) -> Bool {
        guard let version else { return false }
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        if parts[0] != 2 { return parts[0] < 2 }
        if parts[1] != 1 { return parts[1] < 1 }
        return parts[2] <= 332
    }

    static func recover(_ original: SessionTranscript, sessionID: String, events: [ClaudeTelemetryEvent], day: UsageDay? = nil,
                        rates: [String: [String: Double]] = [:], timezone: String? = nil) -> SessionTranscript {
        guard let sid = ClaudeTelemetrySanitizer.session(sessionID), !original.imported else { return original }
        var result = original
        let effectiveTimezone = day?.timezone ?? timezone ?? "UTC"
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

        let hasUncoveredIncompleteOrRequestlessRequests = original.requests.contains { req in
            guard !req.isReplay, !req.isSupplemental, !req.snapshotCovered else { return false }
            if let day, !req.belongs(to: day) { return false }
            let identity = req.telemetryIdentity?.sessionID == sid ? req.telemetryIdentity : nil
            let lacksAllIDs = identity?.requestID == nil && identity?.clientRequestID == nil
            let missingCounter = req.countersUnknown || fields.contains { req.billing.tokens[$0] == nil }
            return lacksAllIDs || missingCounter
        }

        func isUnidentifiableDuplicate(_ event: ClaudeTelemetryEvent, date: Date, model: String, tokens: [String: Int64]) -> Bool {
            let modelKey = ClaudeTelemetryReconciler.modelKey(model)
            let duration = max(0, (event.durationMS ?? 0) / 1_000)
            let earliest = date.addingTimeInterval(-duration - 3_600)
            let latest = date.addingTimeInterval(3_600)
            return (partialIdentityRequests[modelKey] ?? []).contains { idx in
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
        }

        // Pre-carve identified, dated unlinked/service telemetry events out of multi-day
        // `cost-state` remainders across the whole session so they land on their exact days
        // instead of being blocked by `.covered` or approximated across midnight.
        let hasMultiDaySupplemental = result.requests.contains { req in
            guard req.isSupplemental, let sStart = req.accountingIntervalStart,
                  let sEnd = req.accountingIntervalEnd ?? req.timestamp else { return false }
            return UsageDay(date: sStart, timezone: effectiveTimezone) != UsageDay(date: sEnd, timezone: effectiveTimezone)
        }
        if hasMultiDaySupplemental {
            var carvedSeen = Set<String>()
            for event in allEvents.sorted(by: { $0.date == $1.date ? ($0.callKey ?? "") < ($1.callKey ?? "") : $0.date < $1.date }) {
                guard let key = event.callKey, !conflicts.contains(key), carvedSeen.insert(key).inserted,
                      let date = event.timestamp, let model = event.model,
                      ClaudeTelemetrySanitizer.model(model) != nil,
                      let input = event.input, let output = event.output, let read = event.cacheRead, let write = event.cacheWrite,
                      [input, output, read, write].allSatisfy({ $0 >= 0 && $0 <= 1_000_000_000_000 }),
                      let speed = event.speed else { continue }
                let candidates = Set((event.requestID.flatMap { requestIndexes[$0] } ?? [])
                    + (event.clientRequestID.flatMap { clientIndexes[$0] } ?? []))
                guard candidates.isEmpty,
                      let segIdx = ClaudeAccountingCoverage.coveredSegmentIndex(result.claudeAccountingCoverage, model: model, date: date),
                      let suppIdx = result.requests.firstIndex(where: { req in
                          guard req.isSupplemental, req.coverageSegmentIndex == segIdx,
                                ClaudeTelemetryReconciler.modelsAgree(model, req.model),
                                let sStart = req.accountingIntervalStart,
                                let sEnd = req.accountingIntervalEnd ?? req.timestamp else { return false }
                          return UsageDay(date: sStart, timezone: effectiveTimezone) != UsageDay(date: sEnd, timezone: effectiveTimezone)
                      }) else { continue }
                let billingSpeed = speed == .fast ? "fast" : "standard"
                let tokens = Dictionary(uniqueKeysWithValues: zip(fields, [input, output, read, write]))
                let aliases = models.filter { ClaudeTelemetryReconciler.modelsAgree($0, model) }
                guard aliases.count <= 1 || aliases.contains(model),
                      !isUnidentifiableDuplicate(event, date: date, model: model, tokens: tokens),
                      result.requests.count < TranscriptUsageParser.maximumRequests else { continue }
                var cache: [String: Int64] = [:]
                if write > 0 {
                    guard billingSpeed == "standard", let cost = event.costUSD.flatMap({ Double($0) }),
                          let rate = ClaudeTelemetryReconciler.rate(for: model, in: rates),
                          let split = ClaudeCacheTTL.split(cost: cost, input: input, output: output, read: read, write: write, rates: rate)
                    else { continue }
                    cache = split
                }
                var supp = result.requests[suppIdx]
                guard supp.usage.input >= input, supp.usage.output >= output,
                      supp.usage.cacheRead >= read, supp.usage.cacheCreate >= write else { continue }
                let suppExplicitSplit = supp.usage.cacheCreate > 0 && supp.billing.cacheCreation.values.reduce(0, +) == supp.usage.cacheCreate
                if suppExplicitSplit && write > 0 {
                    let s5 = supp.billing.cacheCreation["ephemeral_5m_input_tokens", default: 0]
                    let s1 = supp.billing.cacheCreation["ephemeral_1h_input_tokens", default: 0]
                    let e5 = cache["ephemeral_5m_input_tokens", default: 0]
                    let e1 = cache["ephemeral_1h_input_tokens", default: 0]
                    guard s5 >= e5, s1 >= e1 else { continue }
                    let remWrite = supp.usage.cacheCreate - write
                    supp.billing.cacheCreation = remWrite > 0
                        ? ["ephemeral_5m_input_tokens": s5 - e5, "ephemeral_1h_input_tokens": s1 - e1]
                        : [:]
                }
                supp.usage.input -= input
                supp.usage.output -= output
                supp.usage.cacheRead -= read
                supp.usage.cacheCreate -= write
                supp.billing.tokens["input_tokens"] = supp.usage.input
                supp.billing.tokens["output_tokens"] = supp.usage.output
                supp.billing.tokens["cache_read_input_tokens"] = supp.usage.cacheRead
                supp.billing.tokens["cache_creation_input_tokens"] = supp.usage.cacheCreate
                result.requests[suppIdx] = supp

                let tariffModel = aliases.contains(model) ? model : aliases.first ?? model
                let newIndex = result.requests.count
                if let id = event.requestID { requestIndexes[id, default: []].append(newIndex) }
                if let id = event.clientRequestID { clientIndexes[id, default: []].append(newIndex) }
                result.requests.append(.init(
                    id: "request-telemetry-" + TelemetryJSON.hash(Data((sid + ":" + key).utf8)),
                    model: tariffModel, timestamp: date, eventIDs: [],
                    billing: .init(tokens: tokens, speed: billingSpeed, cacheCreation: cache),
                    usage: .init(input: input, output: output, cacheCreate: write, cacheRead: read, costIsIncomplete: true),
                    sequence: result.requests.count + 1,
                    accountingModel: billingSpeed == "fast" ? tariffModel + "-fast" : nil,
                    telemetryIdentity: .init(sessionID: sid, requestID: event.requestID, clientRequestID: event.clientRequestID),
                    telemetryRecovery: "added",
                    snapshotCovered: true,
                    coverageSegmentIndex: segIdx
                ))
                seen.insert(key)
                recovered += 1
            }
        }

        for event in selected.sorted(by: { $0.date == $1.date ? ($0.callKey ?? "") < ($1.callKey ?? "") : $0.date < $1.date }) {
            guard let key = event.callKey else {
                if let date = event.timestamp, let model = event.model,
                   ClaudeAccountingCoverage.state(result.claudeAccountingCoverage, model: model, date: date) == .covered {
                    continue
                }
                if !hasUncoveredIncompleteOrRequestlessRequests && isLegacyRequestlessTelemetryVersion(event.claudeVersion) {
                    continue
                }
                flagUncertain(event.timestamp)
                continue
            }
            guard !conflicts.contains(key) else { flagUncertain(event.timestamp); continue }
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
                guard !isUnidentifiableDuplicate(event, date: date, model: model, tokens: tokens),
                      result.requests.count < TranscriptUsageParser.maximumRequests else { flagUncertain(date); continue }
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
