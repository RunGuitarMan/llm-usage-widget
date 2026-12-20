import Foundation
import CoreFoundation

/// Claude Code writes cumulative session totals with `modelUsage` (2.1.x
/// `cost-state` rows, older metadata rows). They equal `/usage`: subagent calls
/// whose transcript holds only placeholders, background calls and earlier days
/// of a resumed session are included. Every validated snapshot closes one
/// segment; only its remainder over the transcript becomes a supplemental
/// request, dated by that segment. Tariffs remain the report's own.
enum ClaudeSessionAccounting {
    static func canonical(_ model: String) -> String {
        var value = model.lowercased().split(separator: "/").last.map(String.init) ?? model.lowercased()
        if value.hasSuffix("[1m]") { value.removeLast(4) }
        return value.replacingOccurrences(of: ".", with: "-")
    }

    private struct Total: Equatable {
        var input: Int64 = 0, output: Int64 = 0, read: Int64 = 0, write: Int64 = 0, cost: Double = 0
        var splitKnown = false, write5m: Int64 = 0, write1h: Int64 = 0, hasWebSearch = false
        static func - (lhs: Total, rhs: Total) -> Total {
            let remWrite = lhs.write - rhs.write
            let rem5m = lhs.write5m - rhs.write5m
            let rem1h = lhs.write1h - rhs.write1h
            let validSplit = lhs.splitKnown && rhs.splitKnown && rem5m >= 0 && rem1h >= 0 && rem5m + rem1h == remWrite
            return .init(input: lhs.input - rhs.input, output: lhs.output - rhs.output, read: lhs.read - rhs.read,
                         write: remWrite, cost: lhs.cost - rhs.cost,
                         splitKnown: validSplit, write5m: validSplit ? rem5m : 0, write1h: validSplit ? rem1h : 0,
                         hasWebSearch: lhs.hasWebSearch || rhs.hasWebSearch)
        }
        var isNonNegative: Bool { input >= 0 && output >= 0 && read >= 0 && write >= 0 && cost >= -1e-9 }
        var isEmpty: Bool { input == 0 && output == 0 && read == 0 && write == 0 }
        static let zeroKnownSplit = Total(splitKnown: true)
    }

    private struct Snapshot {
        var sequence: Int
        var origin: String?
        var totals: [String: Total] = [:]
        var names: [String: String] = [:]
        var explicit: Date?
        var through: Date?
        var until: Date?
        var boundary: Date? { explicit ?? through }
    }

    private struct OriginTimeline {
        var sequences: [Int] = []
        var dates: [Date] = []
        var prefixMax: [Date] = []
        var suffixMin: [Date] = []

        mutating func finalize() {
            guard !dates.isEmpty else { return }
            prefixMax = dates
            for i in 1..<dates.count where prefixMax[i - 1] > prefixMax[i] {
                prefixMax[i] = prefixMax[i - 1]
            }
            suffixMin = dates
            if dates.count > 1 {
                for i in stride(from: dates.count - 2, through: 0, by: -1) where suffixMin[i + 1] < suffixMin[i] {
                    suffixMin[i] = suffixMin[i + 1]
                }
            }
        }

        private func lowerBound(_ target: Int) -> Int {
            var lo = 0, hi = sequences.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if sequences[mid] < target { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        private func upperBound(_ target: Int) -> Int {
            var lo = 0, hi = sequences.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if sequences[mid] <= target { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        func maxBefore(_ sequence: Int) -> Date? {
            let idx = lowerBound(sequence)
            return idx > 0 ? prefixMax[idx - 1] : nil
        }

        func minAfter(_ sequence: Int) -> Date? {
            let idx = upperBound(sequence)
            return idx < dates.count ? suffixMin[idx] : nil
        }

        func bounds(after prevSequence: Int, through sequence: Int) -> (min: Date, max: Date)? {
            let start = upperBound(prevSequence)
            let end = upperBound(sequence)
            guard start < end else { return nil }
            var lo = dates[start], hi = lo
            if start + 1 < end {
                for i in (start + 1)..<end {
                    let d = dates[i]
                    if d < lo { lo = d }
                    if d > hi { hi = d }
                }
            }
            return (lo, hi)
        }
    }

    static func annotate(_ original: SessionTranscript) -> SessionTranscript {
        var result = original
        let records = TranscriptUsageParser.records(original)
        var snapshotRows: [(TranscriptRecord, [String: Any])] = []
        var sessions = Set<String>()
        for record in records {
            let row = record.parsedObject
            if row["modelUsage"] is [String: Any] {
                snapshotRows.append((record, row))
            }
            if row["type"] as? String == "assistant", let sid = row["sessionId"] as? String {
                sessions.insert(sid)
            }
        }
        guard !snapshotRows.isEmpty else { return result }
        guard sessions.count <= 1, let session = sessions.first ?? snapshotRows.first?.1["sessionId"] as? String else {
            result.markUsageUncertain(at: nil); return result
        }
        func date(_ row: [String: Any]) -> Date? { TranscriptJSON.date(row["timestamp"] ?? row["created_at"]) }
        var originOf: [Int: String?] = [:]
        var timelines: [String: OriginTimeline] = [:]
        for record in records {
            if originOf[record.sequence] == nil { originOf[record.sequence] = .some(record.origin) }
            let row = record.parsedObject
            if let d = date(row) {
                let key = record.origin ?? ""
                timelines[key, default: .init()].sequences.append(record.sequence)
                timelines[key, default: .init()].dates.append(d)
            }
        }
        for key in timelines.keys {
            timelines[key]?.finalize()
        }

        let indexes = original.requests.indices.filter { !original.requests[$0].isReplay && !original.requests[$0].isSupplemental }
        var tariffNames: [String: String] = [:], ambiguousNames = Set<String>(), fastModels = Set<String>()
        for (key, items) in Dictionary(grouping: indexes.map { original.requests[$0] }, by: { canonical($0.model) }) {
            let names = Set(items.map(\.model))
            if names.count == 1 { tariffNames[key] = names.first! } else { ambiguousNames.insert(key) }
            if items.contains(where: { $0.billing.speed == "fast" }) { fastModels.insert(key) }
        }
        // A request in the snapshot's own file is ordered by position. Other files
        // (subagents) are ordered by time: a total is written when its process
        // ends, and a resumed process records its prompt before any subagent row.
        func before(_ request: TranscriptRequest, _ snapshot: Snapshot) -> Bool? {
            if let origin = originOf[request.sequence], origin == snapshot.origin { return request.sequence < snapshot.sequence }
            guard let time = request.timestamp else { return nil }
            if let explicit = snapshot.explicit { return time <= explicit }
            guard let until = snapshot.until else { return true }
            return time < until
        }

        let fields = ["inputTokens", "outputTokens", "cacheCreationInputTokens", "cacheReadInputTokens"]
        let splitFields = ["cacheCreationEphemeral5mInputTokens", "cacheCreationEphemeral1hInputTokens"]
        var baseline: [String: Total] = [:]
        var previous: Snapshot?
        var assigned = Set<Int>(), covered = Set<Int>()
        var proposals: [TranscriptRequest] = []
        var coverage: [ClaudeAccountingCoverage] = []
        var accepted = false
        var segmentCounter = 0
        for (record, row) in snapshotRows {
            let currentSegmentIndex = segmentCounter
            segmentCounter += 1
            var snapshot = Snapshot(sequence: record.sequence, origin: record.origin, explicit: TranscriptJSON.date(row["timestamp"]))
            var parsed = row["sessionId"] as? String == session
            for (name, value) in TranscriptJSON.object(row["modelUsage"]) where parsed {
                let key = canonical(name), raw = TranscriptJSON.object(value)
                guard snapshot.totals[key] == nil,
                      let counts = TranscriptUsageParser.numbers(raw, keys: fields), counts.count == 4,
                      let splitCounts = TranscriptUsageParser.numbers(raw, keys: splitFields),
                      let searches = raw["webSearchRequests"].flatMap(TranscriptUsageParser.number), searches >= 0,
                      let price = raw["costUSD"] as? NSNumber, CFGetTypeID(price) != CFBooleanGetTypeID(),
                      price.doubleValue.isFinite, price.doubleValue >= 0 else { parsed = false; break }
                let writeTotal = counts[fields[2]]!
                let hasExplicitSplit = splitCounts.count == 2
                let w5 = splitCounts[splitFields[0], default: 0]
                let w1 = splitCounts[splitFields[1], default: 0]
                if hasExplicitSplit && w5 + w1 != writeTotal { parsed = false; break }
                let splitKnown = writeTotal == 0 || hasExplicitSplit
                // Web search charges are included in costUSD; require an explicit 5m/1h split (or zero cache write)
                // so token accounting never guesses cache TTL from a search-inclusive dollar total.
                if searches > 0 && !splitKnown { parsed = false; break }
                snapshot.totals[key] = .init(input: counts[fields[0]]!, output: counts[fields[1]]!, read: counts[fields[3]]!,
                                             write: writeTotal, cost: price.doubleValue,
                                             splitKnown: splitKnown, write5m: splitKnown ? w5 : 0, write1h: splitKnown ? w1 : 0,
                                             hasWebSearch: searches > 0)
                snapshot.names[key] = name
            }
            // A foreign or malformed total is not evidence of a segment boundary.
            guard parsed else { result.markUsageUncertain(at: nil); continue }
            var valid = true
            let originKey = record.origin ?? ""
            let timeline = timelines[originKey]
            snapshot.through = timeline?.maxBefore(record.sequence)
            snapshot.until = timeline?.minAfter(record.sequence)

            var segment: [Int] = []
            let initialBounds = timeline?.bounds(after: previous?.sequence ?? Int.min, through: record.sequence)
            var segmentMinDate = initialBounds?.min
            var segmentMaxDate = initialBounds?.max
            for index in indexes where !assigned.contains(index) {
                let request = original.requests[index]
                guard let isBefore = before(request, snapshot) else {
                    if request.usage.total > 0 || request.countersUnknown { valid = false }
                    continue
                }
                if isBefore { segment.append(index) }
            }
            var observed: [String: Total] = [:]
            for index in segment {
                let request = original.requests[index], key = canonical(request.model)
                guard request.usage.total > 0 || request.countersUnknown else { continue }
                guard let time = request.timestamp else { valid = false; continue }
                if segmentMinDate == nil || time < segmentMinDate! { segmentMinDate = time }
                if segmentMaxDate == nil || time > segmentMaxDate! { segmentMaxDate = time }
                var total = observed[key] ?? .zeroKnownSplit
                total.input += request.usage.input; total.output += request.usage.output
                total.read += request.usage.cacheRead; total.write += request.usage.cacheCreate
                if request.usage.cacheCreate > 0 {
                    if request.billing.cacheCreation.values.reduce(0, +) == request.usage.cacheCreate {
                        let h1 = request.billing.cacheCreation["ephemeral_1h_input_tokens", default: 0]
                        total.write5m += request.usage.cacheCreate - h1
                        total.write1h += h1
                    } else {
                        total.splitKnown = false
                    }
                }
                observed[key] = total
            }
            if !Set(observed.keys).isSubset(of: snapshot.totals.keys) || !ambiguousNames.isDisjoint(with: observed.keys)
                || !fastModels.isDisjoint(with: observed.keys) { valid = false }
            // The cumulative total normally continues across a resume. Claude Code
            // restarts it when another session of the project ended in between.
            func remainders(from base: [String: Total]) -> [String: Total]? {
                guard Set(base.keys).isSubset(of: snapshot.totals.keys) else { return nil }
                var output: [String: Total] = [:]
                for (key, total) in snapshot.totals {
                    var remainder = total - (base[key] ?? .zeroKnownSplit) - (observed[key] ?? .zeroKnownSplit)
                    guard remainder.isNonNegative else { return nil }
                    remainder.cost = max(0, total.cost - (base[key]?.cost ?? 0))
                    output[key] = remainder
                }
                return output
            }
            let remainder = valid ? (remainders(from: baseline) ?? (previous == nil ? nil : remainders(from: [:]))) : nil
            let start = previous?.boundary
            let models = Set(snapshot.totals.keys).union(observed.keys)
            if let remainder {
                let allSegmentIDs = segment.map { original.requests[$0].id }
                for key in remainder.keys.sorted() {
                    let value = remainder[key]!
                    guard !value.isEmpty else { continue }
                    guard let first = segmentMinDate, let last = segmentMaxDate else { valid = false; break }
                    let model = tariffNames[key] ?? snapshot.names[key].map { $0.hasSuffix("[1m]") ? String($0.dropLast(4)) : $0 } ?? key
                    let shared = segment.filter { canonical(original.requests[$0].model) == key }.map { original.requests[$0].id }
                    let cacheCreation: [String: Int64] = (value.write > 0 && value.splitKnown)
                        ? ["ephemeral_5m_input_tokens": value.write5m, "ephemeral_1h_input_tokens": value.write1h]
                        : [:]
                    proposals.append(.init(id: "request-accounting-\(record.sequence)-\(proposals.count)", model: model,
                        timestamp: last, eventIDs: [], billing: .init(tokens: ["input_tokens": value.input, "output_tokens": value.output,
                            "cache_read_input_tokens": value.read, "cache_creation_input_tokens": value.write], cacheCreation: cacheCreation),
                        usage: .init(input: value.input, output: value.output, cacheCreate: value.write, cacheRead: value.read, costIsIncomplete: true),
                        sequence: record.sequence, accountingIntervalStart: first, accountingIntervalEnd: last,
                        snapshotCost: value.hasWebSearch ? nil : value.cost, snapshotCoveredIDs: shared,
                        snapshotAllSegmentIDs: allSegmentIDs, coverageSegmentIndex: currentSegmentIndex,
                        supplementalSpanStart: first, supplementalSpanEnd: last))
                }
            }
            let isCovered = remainder != nil && valid
            if isCovered {
                accepted = true
                covered.formUnion(segment)
            } else {
                // Keep the known transcript part. Placeholders stay unknown and
                // telemetry may still complete this segment.
                proposals.removeAll { $0.sequence == record.sequence }
                let dates = segment.compactMap { original.requests[$0].timestamp }
                if dates.isEmpty { result.markUsageUncertain(at: nil) } else { for day in Set(dates) { result.markUsageUncertain(at: day) } }
            }
            coverage += models.sorted().map { .init(model: $0, through: snapshot.boundary, until: snapshot.explicit ?? snapshot.until, start: start, covered: isCovered, segmentIndex: currentSegmentIndex) }
            assigned.formUnion(segment)
            // Later totals are compared with this one even when this segment is
            // unexplained, e.g. a counter restarted inside it.
            baseline = snapshot.totals
            previous = snapshot
        }
        for index in covered { result.requests[index].snapshotCovered = true }
        result.claudeSnapshotValidated = accepted
        result.claudeAccountingCoverage = coverage
        result.requests += proposals
        return result
    }

    /// Restore the cache-write TTL of each remainder from Claude's own cost delta:
    /// the remainder's cost minus the transcript requests of the same segment.
    /// Without a unique solution the 5-minute fallback stays and is disclosed.
    static func resolveCacheTTL(_ transcript: inout SessionTranscript, rates: [String: [String: Double]]) {
        let byID = Dictionary(transcript.requests.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var fallback = false
        for index in transcript.requests.indices {
            let request = transcript.requests[index]
            guard request.isSupplemental, let delta = request.snapshotCost else { continue }
            let alreadySplit = request.usage.cacheCreate > 0
                && request.billing.cacheCreation.values.reduce(0, +) == request.usage.cacheCreate
            guard let rate = ClaudeTelemetryReconciler.rate(for: request.model, in: rates) else {
                if request.usage.cacheCreate > 0 && !alreadySplit { fallback = true }
                continue
            }
            if ClaudeCacheTTL.isTiered(rate), request.usage.input + request.usage.cacheRead + request.usage.cacheCreate > 200_000 {
                // A tiered tariff cannot be applied to an aggregate faithfully.
                transcript.markUsageUncertain(at: request.timestamp)
            }
            guard request.usage.cacheCreate > 0, !alreadySplit else { continue }
            var shared = 0.0
            var solvable = true
            for id in request.snapshotCoveredIDs {
                guard let other = byID[id], let cost = ClaudeCacheTTL.cost(other, rates: rate) else { solvable = false; break }
                shared += cost
            }
            if solvable, let split = ClaudeCacheTTL.split(cost: delta - shared, input: request.usage.input, output: request.usage.output,
                                                          read: request.usage.cacheRead, write: request.usage.cacheCreate, rates: rate) {
                transcript.requests[index].billing.cacheCreation = split
            } else { fallback = true }
        }
        if fallback {
            let notice = L10n.text("Для записи кэша без разбивки TTL применена ставка 5 минут.")
            if !transcript.notices.contains(notice) { transcript.notices.append(notice) }
        }
    }

    static func distributed(_ transcript: SessionTranscript, timezone: String) -> SessionTranscript {
        let needsDistribution = transcript.requests.contains { req in
            guard req.isSupplemental, let start = req.accountingIntervalStart,
                  let end = req.accountingIntervalEnd ?? req.timestamp else { return false }
            return UsageDay(date: start, timezone: timezone) != UsageDay(date: end, timezone: timezone)
        }
        guard needsDistribution else { return transcript }
        var copy = transcript
        distributeRemainders(&copy, timezone: timezone)
        return copy
    }

    /// Partition multi-day cumulative `cost-state` remainders proportionally across
    /// the segment's active days in `timezone`, conserving 100% of every token bucket.
    static func distributeRemainders(_ transcript: inout SessionTranscript, timezone: String) {
        let byID = Dictionary(transcript.requests.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var updated: [TranscriptRequest] = []
        updated.reserveCapacity(transcript.requests.count + 4)

        func activityWeight(_ req: TranscriptRequest) -> Double {
            20.0 * Double(max(0, req.usage.input))
                + 100.0 * Double(max(0, req.usage.output))
                + 25.0 * Double(max(0, req.usage.cacheCreate))
                + Double(max(0, req.usage.cacheRead))
                + 1.0
        }

        func partition(_ total: Int64, weights: [Double]) -> [Int64] {
            guard !weights.isEmpty else { return [] }
            guard total > 0, weights.count > 1 else {
                var single = [Int64](repeating: 0, count: weights.count)
                if !single.isEmpty { single[0] = max(0, total) }
                return single
            }
            let sumWeights = weights.reduce(0, +)
            guard sumWeights > 0, sumWeights.isFinite else {
                var even = [Int64](repeating: total / Int64(weights.count), count: weights.count)
                let rem = Int(total % Int64(weights.count))
                for i in 0..<rem { even[weights.count - 1 - i] += 1 }
                return even
            }
            var parts = [Int64](repeating: 0, count: weights.count)
            var fractions: [(index: Int, frac: Double, weight: Double)] = []
            fractions.reserveCapacity(weights.count)
            var assigned: Int64 = 0
            for (index, weight) in weights.enumerated() {
                let exact = Double(total) * (weight / sumWeights)
                let whole = min(total - assigned, max(0, Int64(floor(exact))))
                parts[index] = whole
                assigned += whole
                fractions.append((index, exact - Double(whole), weight))
            }
            let leftover = Int(max(0, total - assigned))
            if leftover > 0 {
                let order = fractions.sorted { a, b in
                    if abs(a.frac - b.frac) > 1e-12 { return a.frac > b.frac }
                    if abs(a.weight - b.weight) > 1e-12 { return a.weight > b.weight }
                    return a.index > b.index
                }
                for item in order.prefix(min(leftover, order.count)) {
                    parts[item.index] += 1
                }
            }
            return parts
        }

        for request in transcript.requests {
            guard request.isSupplemental,
                  let start = request.accountingIntervalStart,
                  let end = request.accountingIntervalEnd ?? request.timestamp else {
                updated.append(request)
                continue
            }
            guard request.usage.total > 0 else { continue }
            let startDay = UsageDay(date: start, timezone: timezone)
            let endDay = UsageDay(date: end, timezone: timezone)
            guard startDay != endDay else {
                updated.append(request)
                continue
            }

            let sameModelObserved: [TranscriptRequest] = request.snapshotCoveredIDs.compactMap { byID[$0] }.filter {
                !$0.isReplay && !$0.isSupplemental && $0.timestamp != nil && ($0.usage.total > 0 || $0.countersUnknown)
            } + transcript.requests.filter {
                !$0.isReplay && !$0.isSupplemental && $0.telemetryRecovery == "added"
                    && $0.coverageSegmentIndex != nil && $0.coverageSegmentIndex == request.coverageSegmentIndex
                    && ClaudeTelemetryReconciler.modelsAgree($0.model, request.model)
                    && $0.timestamp != nil
            }
            let anyModelObserved: [TranscriptRequest] = sameModelObserved.isEmpty
                ? request.snapshotAllSegmentIDs.compactMap { byID[$0] }.filter {
                    !$0.isReplay && !$0.isSupplemental && $0.timestamp != nil && ($0.usage.total > 0 || $0.countersUnknown)
                }
                : sameModelObserved

            struct DayBucket {
                var day: UsageDay
                var weight: Double
                var representativeDate: Date
            }

            let buckets: [DayBucket]
            if !anyModelObserved.isEmpty {
                var grouped: [UsageDay: (weight: Double, maxDate: Date)] = [:]
                for obs in anyModelObserved {
                    guard let ts = obs.timestamp else { continue }
                    let d = UsageDay(date: ts, timezone: timezone)
                    let w = activityWeight(obs)
                    if let existing = grouped[d] {
                        grouped[d] = (existing.weight + w, max(existing.maxDate, ts))
                    } else {
                        grouped[d] = (w, ts)
                    }
                }
                buckets = grouped.keys.sorted { $0.date < $1.date }.map { day in
                    let entry = grouped[day]!
                    return DayBucket(day: day, weight: entry.weight, representativeDate: entry.maxDate)
                }
            } else {
                var days: [UsageDay] = []
                var cursor = startDay
                while cursor.date <= endDay.date && days.count < 366 {
                    days.append(cursor)
                    let next = cursor.adding(days: 1)
                    if next.date <= cursor.date { break }
                    cursor = next
                }
                if days.isEmpty { days = [startDay, endDay] }
                buckets = days.map { day in
                    let clamped = min(max(start, day.date), day.end.addingTimeInterval(-0.001))
                    return DayBucket(day: day, weight: 1.0, representativeDate: clamped)
                }
            }

            if buckets.count == 1 {
                var single = request
                let b = buckets[0]
                single.timestamp = b.representativeDate
                single.accountingIntervalStart = b.day.date
                single.accountingIntervalEnd = b.representativeDate
                single.isDistributedSupplemental = false
                single.supplementalSpanStart = request.supplementalSpanStart ?? start
                single.supplementalSpanEnd = request.supplementalSpanEnd ?? end
                updated.append(single)
                continue
            }

            let weights = buckets.map(\.weight)
            let sumWeights = max(1e-12, weights.reduce(0, +))
            let inputs = partition(request.usage.input, weights: weights)
            let outputs = partition(request.usage.output, weights: weights)
            let reads = partition(request.usage.cacheRead, weights: weights)
            let writeTotal = request.usage.cacheCreate
            let hasExplicitSplit = writeTotal > 0 && request.billing.cacheCreation.values.reduce(0, +) == writeTotal
            let writes5m = hasExplicitSplit ? partition(request.billing.cacheCreation["ephemeral_5m_input_tokens", default: 0], weights: weights) : []
            let writes1h = hasExplicitSplit ? partition(request.billing.cacheCreation["ephemeral_1h_input_tokens", default: 0], weights: weights) : []
            let writes = hasExplicitSplit
                ? zip(writes5m, writes1h).map(+)
                : partition(writeTotal, weights: weights)

            for (idx, bucket) in buckets.enumerated() {
                let inp = inputs[idx], out = outputs[idx], rd = reads[idx], wr = writes[idx]
                guard inp + out + rd + wr > 0 else { continue }
                var slice = request
                slice.id = "\(request.id)-day-\(bucket.day.key)"
                slice.timestamp = bucket.representativeDate
                slice.accountingIntervalStart = bucket.day.date
                slice.accountingIntervalEnd = bucket.representativeDate
                slice.isDistributedSupplemental = true
                slice.supplementalSpanStart = request.supplementalSpanStart ?? start
                slice.supplementalSpanEnd = request.supplementalSpanEnd ?? end
                let cacheCreation: [String: Int64] = (wr > 0 && hasExplicitSplit)
                    ? ["ephemeral_5m_input_tokens": writes5m[idx], "ephemeral_1h_input_tokens": writes1h[idx]]
                    : [:]
                slice.billing = .init(tokens: [
                    "input_tokens": inp,
                    "output_tokens": out,
                    "cache_read_input_tokens": rd,
                    "cache_creation_input_tokens": wr
                ], speed: request.billing.speed, cacheCreation: cacheCreation)
                let sliceCost = request.priced ? request.usage.cost * (bucket.weight / sumWeights) : 0
                slice.usage = .init(input: inp, output: out, cacheCreate: wr, cacheRead: rd,
                                    cost: sliceCost, costIsIncomplete: request.priced ? request.usage.costIsIncomplete : true)
                updated.append(slice)
            }
        }
        transcript.requests = updated
    }
}

/// Telemetry and session totals carry only an aggregate cache write. Claude's
/// own cost of that call or segment determines the 5m/1h split exactly.
enum ClaudeCacheTTL {
    static func isTiered(_ rates: [String: Double]) -> Bool { rates.keys.contains { $0.contains("Above200k") } }
    /// ccusage and Claude Code price a one-hour write at twice the input rate
    /// unless the tariff names its own one-hour rate.
    static func hourRate(_ rates: [String: Double], input: Double) -> Double { rates["cacheCreationInputTokenCostAbove1hr"] ?? input * 2 }

    /// Claude's price of a known transcript request at standard speed.
    static func cost(_ request: TranscriptRequest, rates: [String: Double]) -> Double? {
        guard request.billing.speed != "fast", !isTiered(rates),
              let input = rates["inputCostPerToken"], let output = rates["outputCostPerToken"],
              let read = rates["cacheReadInputTokenCost"], let write = rates["cacheCreationInputTokenCost"] else { return nil }
        let hour = request.billing.cacheCreation["ephemeral_1h_input_tokens", default: 0]
        let split = request.billing.cacheCreation.values.reduce(0, +)
        let total = request.usage.cacheCreate
        // A zero or empty breakdown leaves the aggregate at the 5-minute rate.
        let hourTokens = split == total ? hour : 0
        return Double(request.usage.input) * input + Double(request.usage.output) * output + Double(request.usage.cacheRead) * read
            + Double(total - hourTokens) * write + Double(hourTokens) * hourRate(rates, input: input)
    }

    static func split(cost: Double, input: Int64, output: Int64, read: Int64, write: Int64, rates: [String: Double]) -> [String: Int64]? {
        guard write > 0, cost.isFinite, !isTiered(rates),
              let inputRate = rates["inputCostPerToken"], let outputRate = rates["outputCostPerToken"],
              let readRate = rates["cacheReadInputTokenCost"], let minute = rates["cacheCreationInputTokenCost"] else { return nil }
        let rest = cost - Double(input) * inputRate - Double(output) * outputRate - Double(read) * readRate
        let tolerance = max(1e-9, abs(cost) * 1e-9)
        if abs(rest - Double(write) * minute) <= tolerance {
            return ["ephemeral_5m_input_tokens": write, "ephemeral_1h_input_tokens": 0]
        }
        let oneHour = Self.hourRate(rates, input: inputRate)
        guard oneHour > minute else { return nil }
        let hours = (rest - Double(write) * minute) / (oneHour - minute)
        let rounded = hours.rounded()
        guard rounded >= 0, rounded <= Double(write), abs(hours - rounded) * (oneHour - minute) <= tolerance else { return nil }
        let hour = Int64(rounded)
        return ["ephemeral_5m_input_tokens": write - hour, "ephemeral_1h_input_tokens": hour]
    }
}
