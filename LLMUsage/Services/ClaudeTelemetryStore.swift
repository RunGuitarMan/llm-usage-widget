import Foundation
import Darwin

/// A synchronous gate is closed before stopping the socket. Actor work already
/// queued cannot append after the user disables collection.
final class TelemetryWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    func set(_ value: Bool) { lock.lock(); active = value; lock.unlock() }
    func withOpen<T>(_ action: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard active else { throw TelemetryFailure.disabled }
        return try action()
    }
}

struct TelemetryCoverage: Codable, Sendable, Equatable {
    struct Interval: Codable, Sendable, Equatable { var start: Date; var end: Date? }
    var intervals: [Interval] = []
    var reasons: Set<String> = ["collection_may_be_partial"]
    var ignored = 0
    var rejected = 0
    var unmatched = 0
    var corrupted = 0
    var removed = 0
    var lastPacket: Date?
    var lastAPIEvent: Date?
    var lastWrite: Date?
}
struct TelemetrySessionSummary: Codable, Sendable, Identifiable {
    var id: String
    var first: Date
    var last: Date
    var lastReceived: Date
    var events: Int
    var requests: Int
    var errors: Int
    var conflicts: Int
    var models: [String]
}
struct TelemetrySnapshot: Sendable {
    let sessions: [String: [ClaudeTelemetryEvent]]
    let coverage: TelemetryCoverage
    let bytes: Int
    let summaries: [TelemetrySessionSummary]
    /// Constructed on the storage actor, never recalculated while SwiftUI reads
    /// status/count labels. Large sessions cannot put fingerprinting on main.
    init(sessions: [String: [ClaudeTelemetryEvent]] = [:], coverage: TelemetryCoverage = .init(), bytes: Int = 0) {
        self.sessions = sessions; self.coverage = coverage; self.bytes = bytes
        summaries = sessions.compactMap { id, events in
            Self.makeSummary(id: id, events: events)
        }.sorted { $0.last > $1.last }
    }
    init(sessions: [String: [ClaudeTelemetryEvent]], coverage: TelemetryCoverage, bytes: Int, summaries: [TelemetrySessionSummary]) {
        self.sessions = sessions
        self.coverage = coverage
        self.bytes = bytes
        self.summaries = summaries
    }
    static func makeSummary(id: String, events: [ClaudeTelemetryEvent]) -> TelemetrySessionSummary? {
        guard !events.isEmpty else { return nil }
        var first = events[0].date
        var last = first
        var received = events[0].receivedAt
        var requests = 0
        var errors = 0
        var models = Set<String>()
        for event in events {
            let d = event.date
            if d < first { first = d }
            if d > last { last = d }
            if event.receivedAt > received { received = event.receivedAt }
            if event.kind == .apiRequest { requests += 1 }
            else if event.kind == .apiError { errors += 1 }
            if let model = event.model { models.insert(model) }
        }
        return TelemetrySessionSummary(
            id: id,
            first: first,
            last: last,
            lastReceived: received,
            events: events.count,
            requests: requests,
            errors: errors,
            conflicts: Self.conflictingKeys(events).count,
            models: models.sorted()
        )
    }
    static func conflictingKeys(_ events: [ClaudeTelemetryEvent]) -> Set<String> {
        guard events.count > 1 else { return [] }
        var seenFingerprintByKey: [String: String] = [:]
        var conflicts = Set<String>()
        for event in events {
            guard let key = event.callKey, !conflicts.contains(key) else { continue }
            let fp = event.fingerprint
            if let existing = seenFingerprintByKey[key] {
                if existing != fp { conflicts.insert(key) }
            } else {
                seenFingerprintByKey[key] = fp
            }
        }
        return conflicts
    }
}

actor ClaudeTelemetryStore {
    static let shared: ClaudeTelemetryStore = {
        // A report can open storage before the settings coordinator starts.
        // Honor the saved retention immediately, especially a 90-day history.
        let days = UserDefaults.standard.integer(forKey: "telemetry.retention")
        return ClaudeTelemetryStore(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LLMUsage/Telemetry"),
            retentionDays: [7, 30, 90].contains(days) ? days : 30)
    }()
    let directory: URL
    nonisolated let gate = TelemetryWriteGate()
    private let quota: Int
    private var retentionDays: Int
    private var loaded = false
    private var sessions: [String: [ClaudeTelemetryEvent]] = [:]
    private var fingerprints: [String: Set<String>] = [:]
    private var summariesBySession: [String: TelemetrySessionSummary] = [:]
    private var summaryDataBySession: [String: Data] = [:]
    private var summaryBytesTotal = 0
    private var eventBytesTotal = 0
    private var coverage = TelemetryCoverage()
    private var byteCounts: [String: Int] = [:]
    private let failWrite: @Sendable () throws -> Void

    init(directory: URL, retentionDays: Int = 30, quota: Int = 100 * 1024 * 1024, failWrite: @escaping @Sendable () throws -> Void = {}) {
        self.directory = directory; self.retentionDays = retentionDays; self.quota = quota; self.failWrite = failWrite
    }
    private func load() throws {
        guard !loaded else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { loaded = true; return }
        try TelemetryFiles.validate(directory, directory: true)
        if let data = try? TelemetryFiles.read(directory.appendingPathComponent("coverage.json")),
           let saved = try? TelemetryJSON.decode(TelemetryCoverage.self, data) { coverage = saved }
        else { coverage.reasons.insert("coverage_rebuilt") }
        if let last = coverage.intervals.last, last.end == nil {
            coverage.intervals[coverage.intervals.count - 1].end = coverage.lastWrite ?? last.start
            coverage.reasons.insert("unclean_shutdown")
        }
        // The index is a cache only. Rebuild from bounded, private session files.
        for folder in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard let sid = ClaudeTelemetrySanitizer.session(folder.lastPathComponent), sid == folder.lastPathComponent else { continue }
            try TelemetryFiles.validate(folder, directory: true)
            let url = folder.appendingPathComponent("events.jsonl")
            let data = try TelemetryFiles.read(url, limit: pendingLimit)
            var events: [ClaudeTelemetryEvent] = []; var keys = Set<String>(); var damaged = false
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() where !line.isEmpty {
                guard index < lines.count - 1, let event = try? TelemetryJSON.decode(ClaudeTelemetryEvent.self, Data(line)),
                      Self.valid(event), event.sessionID == sid else { coverage.corrupted += 1; damaged = true; continue }
                if keys.insert(event.fingerprint).inserted { events.append(event) }
            }
            setByteCount(data.count, for: sid)
            sessions[sid] = events; fingerprints[sid] = keys
            try updateSummaryCache(for: sid)
            if damaged {
                coverage.reasons.insert("corrupt_or_truncated_events")
                // Never append to a torn record or preserve unknown fields from disk.
                try persist(sid, events)
            }
        }
        // Events commit before metadata. Recover activity after a crash between
        // those commits without treating startup or a self-test as a new API event.
        if let received = sessions.values.flatMap({ $0 }).map(\.receivedAt).max(),
           coverage.lastAPIEvent == nil || received > coverage.lastAPIEvent! {
            coverage.lastAPIEvent = received
            coverage.lastPacket = max(coverage.lastPacket ?? received, received)
            coverage.lastWrite = max(coverage.lastWrite ?? received, received)
            coverage.reasons.insert("activity_recovered_from_events")
        }
        loaded = true
        _ = try maintain(now: Date())
        try saveMetadata(dirtySessions: nil)
    }
    private static func valid(_ event: ClaudeTelemetryEvent) -> Bool {
        guard event.schemaVersion == 1, ClaudeTelemetrySanitizer.session(event.sessionID) != nil,
              event.requestID.map({ ClaudeTelemetrySanitizer.identifier($0) != nil }) ?? true,
              event.clientRequestID.map({ ClaudeTelemetrySanitizer.identifier($0) != nil }) ?? true,
              event.model.map({ ClaudeTelemetrySanitizer.model($0) != nil }) ?? true,
              event.costUSD.map({ ClaudeTelemetrySanitizer.decimal($0) != nil }) ?? true,
              event.durationMS.map({ $0.isFinite && $0 >= 0 }) ?? true,
              [event.input, event.output, event.cacheRead, event.cacheWrite, event.sequence, event.costMicros, event.attempt].compactMap({ $0 }).allSatisfy({ $0 >= 0 }) else { return false }
        return true
    }
    func setCollecting(_ enabled: Bool, now: Date = Date()) throws {
        if !enabled { gate.set(false) }
        try load()
        if enabled {
            try TelemetryFiles.createDirectory(directory)
            if coverage.intervals.last?.end != nil || coverage.intervals.isEmpty { coverage.intervals.append(.init(start: now)) }
        } else if !coverage.intervals.isEmpty && coverage.intervals.last?.end == nil {
            coverage.intervals[coverage.intervals.count - 1].end = now
        }
        if coverage.intervals.count > 512 { coverage.intervals.removeFirst(coverage.intervals.count - 512); coverage.reasons.insert("older_intervals_pruned") }
        if FileManager.default.fileExists(atPath: directory.path) { try saveMetadata(dirtySessions: []) }
        if enabled { gate.set(true) }
    }
    @discardableResult
    func accept(_ batch: ClaudeTelemetryBatch, now: Date = Date()) throws -> Int {
        try load()
        return try gate.withOpen {
            try failWrite()
            try TelemetryFiles.createDirectory(directory)
            var accepted = 0
            var dirtySessions = Set<String>()
            for (sid, incoming) in Dictionary(grouping: batch.events, by: \.sessionID) {
                guard incoming.allSatisfy(Self.valid) else { throw TelemetryFailure.invalidJSON }
                var keys = fingerprints[sid] ?? []
                let unique = incoming.filter { keys.insert($0.fingerprint).inserted }
                if !unique.isEmpty {
                    let events = (sessions[sid] ?? []) + unique
                    try persist(sid, events)
                    // Update memory after the durable event commit even if a later
                    // metadata write fails. A retried OTLP batch remains idempotent.
                    sessions[sid] = events; fingerprints[sid] = keys
                    try updateSummaryCache(for: sid)
                    dirtySessions.insert(sid)
                    accepted += unique.count
                }
            }
            coverage.ignored += batch.ignored; coverage.rejected += batch.rejected; coverage.unmatched += batch.unmatched
            coverage.lastPacket = now
            if !batch.events.isEmpty { coverage.lastAPIEvent = now }
            if batch.rejected + batch.unmatched > 0 { coverage.reasons.insert("rejected_or_unattributed_events") }
            coverage.lastWrite = now
            dirtySessions.formUnion(try maintain(now: now))
            try saveMetadata(dirtySessions: dirtySessions)
            return accepted
        }
    }
    func rejectPacket() throws {
        try load()
        try gate.withOpen {
            coverage.rejected += 1; coverage.reasons.insert("rejected_packets"); try saveMetadata(dirtySessions: [])
        }
    }
    func snapshot() throws -> TelemetrySnapshot {
        try load()
        let orderedSummaries = summariesBySession.values.sorted { $0.last > $1.last }
        return .init(sessions: sessions, coverage: coverage, bytes: try storageBytes(), summaries: orderedSummaries)
    }
    func eventsForAccounting(on _: UsageDay) throws -> [String: [ClaudeTelemetryEvent]] {
        try load()
        return sessions
    }
    func events(sessionID: String) throws -> [ClaudeTelemetryEvent] { try load(); return sessions[sessionID.lowercased()] ?? [] }
    func setRetention(_ days: Int, now: Date = Date()) throws {
        guard [7, 30, 90].contains(days) else { throw TelemetryFailure.storage }
        retentionDays = days; try load()
        let dirty = try maintain(now: now)
        if FileManager.default.fileExists(atPath: directory.path) { try saveMetadata(dirtySessions: dirty) }
    }
    func delete(sessionIDs: Set<String>? = nil) throws {
        try load()
        var dirty = Set<String>()
        for sid in sessions.keys.sorted() where sessionIDs == nil || sessionIDs!.contains(sid) {
            try remove(sid, reason: "user_deleted_events")
            dirty.insert(sid)
        }
        if FileManager.default.fileExists(atPath: directory.path) { try saveMetadata(dirtySessions: dirty) }
    }
    // A bounded incoming packet can temporarily cross quota before oldest-first
    // cleanup. Rejecting at quota here would prevent that cleanup from ever running.
    private var pendingLimit: Int { max(quota, 16 * 1024 * 1024) + TelemetryHTTPParser.bodyLimit }
    private func setByteCount(_ count: Int, for sid: String) {
        if let old = byteCounts[sid] { eventBytesTotal -= old }
        byteCounts[sid] = count
        eventBytesTotal += count
    }
    private func updateSummaryCache(for sid: String) throws {
        if let oldData = summaryDataBySession.removeValue(forKey: sid) {
            summaryBytesTotal -= oldData.count
        }
        summariesBySession.removeValue(forKey: sid)
        guard let events = sessions[sid], let summary = TelemetrySnapshot.makeSummary(id: sid, events: events) else {
            return
        }
        let encoded = try TelemetryJSON.encode(summary)
        summariesBySession[sid] = summary
        summaryDataBySession[sid] = encoded
        summaryBytesTotal += encoded.count
    }
    private func persist(_ sid: String, _ events: [ClaudeTelemetryEvent]) throws {
        guard ClaudeTelemetrySanitizer.session(sid) == sid else { throw TelemetryFailure.storage }
        var data = Data()
        data.reserveCapacity(events.count * 256)
        for event in events {
            let line = try autoreleasepool { try TelemetryJSON.encode(event) }
            data.append(line)
            data.append(10)
        }
        // Bound a single session too; no silent truncation when the quota is impossible.
        guard data.count <= pendingLimit else { throw TelemetryFailure.quota }
        let folder = directory.appendingPathComponent(sid)
        try TelemetryFiles.createDirectory(folder)
        try TelemetryFiles.atomic(data, to: folder.appendingPathComponent("events.jsonl"))
        setByteCount(data.count, for: sid)
    }
    private func maintain(now: Date) throws -> Set<String> {
        var dirty = Set<String>()
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86400)
        for sid in sessions.keys.sorted() {
            let old = sessions[sid] ?? []
            let keep = old.filter { $0.date >= cutoff }
            if keep.count != old.count {
                dirty.insert(sid)
                coverage.removed += old.count - keep.count; coverage.reasons.insert("retention_removed_events")
                if keep.isEmpty { try remove(sid, reason: "retention_removed_events", count: false) }
                else {
                    try persist(sid, keep)
                    sessions[sid] = keep; fingerprints[sid] = Set(keep.map(\.fingerprint))
                    try updateSummaryCache(for: sid)
                }
            }
        }
        // Remove oldest individual deliveries, including old portions of resumed
        // sessions. Persist the gap before a subsequent packet can be acknowledged.
        while try storageBytes() > quota {
            var excess = try storageBytes() - quota
            let ordered = sessions.flatMap { sid, events in events.map { (sid, $0) } }.sorted { $0.1.receivedAt < $1.1.receivedAt }
            guard !ordered.isEmpty else { throw TelemetryFailure.quota }
            var removed: [String: Set<String>] = [:]
            for (sid, event) in ordered where excess > 0 {
                removed[sid, default: []].insert(event.fingerprint)
                excess -= try autoreleasepool { try TelemetryJSON.encode(event).count } + 1
            }
            for (sid, keys) in removed {
                dirty.insert(sid)
                let keep = sessions[sid, default: []].filter { !keys.contains($0.fingerprint) }
                coverage.removed += keys.count; coverage.reasons.insert("quota_removed_events")
                if keep.isEmpty { try remove(sid, reason: "quota_removed_events", count: false) }
                else {
                    try persist(sid, keep)
                    sessions[sid] = keep; fingerprints[sid] = Set(keep.map(\.fingerprint))
                    try updateSummaryCache(for: sid)
                }
            }
        }
        return dirty
    }
    private func storageBytes() throws -> Int {
        let count = summaryDataBySession.count
        let indexAndSummaries = count == 0 ? 2 : (1 + count + 2 * summaryBytesTotal)
        return try eventBytesTotal + indexAndSummaries + TelemetryJSON.encode(coverage).count
    }

    private func remove(_ sid: String, reason: String, count: Bool = true) throws {
        let folder = directory.appendingPathComponent(sid)
        if FileManager.default.fileExists(atPath: folder.path) { try TelemetryFiles.validate(folder, directory: true); try FileManager.default.removeItem(at: folder) }
        if count { coverage.removed += sessions[sid]?.count ?? 0 }
        coverage.reasons.insert(reason)
        sessions.removeValue(forKey: sid)
        fingerprints.removeValue(forKey: sid)
        if let oldBytes = byteCounts.removeValue(forKey: sid) { eventBytesTotal -= oldBytes }
        if let oldSummary = summaryDataBySession.removeValue(forKey: sid) { summaryBytesTotal -= oldSummary.count }
        summariesBySession.removeValue(forKey: sid)
    }
    private func saveMetadata(dirtySessions: Set<String>? = nil) throws {
        try TelemetryFiles.createDirectory(directory)
        if let dirtySessions {
            for sid in dirtySessions.sorted() {
                if let summaryData = summaryDataBySession[sid] {
                    try TelemetryFiles.atomic(summaryData, to: directory.appendingPathComponent(sid).appendingPathComponent("summary.json"))
                }
            }
        } else {
            for sid in summaryDataBySession.keys.sorted() {
                if let summaryData = summaryDataBySession[sid] {
                    try TelemetryFiles.atomic(summaryData, to: directory.appendingPathComponent(sid).appendingPathComponent("summary.json"))
                }
            }
        }
        let indexURL = directory.appendingPathComponent("index.json")
        if dirtySessions == nil || !(dirtySessions!.isEmpty) || !FileManager.default.fileExists(atPath: indexURL.path) {
            let orderedIds = summariesBySession.values.sorted { $0.last > $1.last }.map(\.id)
            var indexData = Data()
            indexData.reserveCapacity(summaryBytesTotal + orderedIds.count + 2)
            indexData.append(91)
            for (idx, sid) in orderedIds.enumerated() {
                if idx > 0 { indexData.append(44) }
                if let data = summaryDataBySession[sid] { indexData.append(data) }
            }
            indexData.append(93)
            try TelemetryFiles.atomic(indexData, to: indexURL)
        }
        try TelemetryFiles.atomic(TelemetryJSON.encode(coverage), to: directory.appendingPathComponent("coverage.json"))
    }
}

enum TelemetryFiles {
    static func validate(_ url: URL, directory: Bool) throws {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_uid == getuid(), s.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              s.st_mode & 0o077 == 0, directory || s.st_nlink == 1 else { throw TelemetryFailure.storage }
    }
    static func createDirectory(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try validate(url, directory: true); return }
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) { try createDirectory(parent) }
        guard mkdir(url.path, 0o700) == 0 else { throw TelemetryFailure.storage }
        try validate(url, directory: true)
    }
    static func read(_ url: URL, limit: Int = 16 * 1024 * 1024) throws -> Data {
        try validate(url, directory: false)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw TelemetryFailure.storage }; defer { close(fd) }
        var s = stat(); guard fstat(fd, &s) == 0, s.st_size <= limit else { throw TelemetryFailure.storage }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }
    static func atomic(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent(); try validate(parent, directory: true)
        let temp = parent.appendingPathComponent(".tmp-" + UUID().uuidString)
        let fd = open(temp.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TelemetryFailure.storage }
        defer { close(fd); unlink(temp.path) }
        try ClaudeSettingsEnvEditor.writeAll(data, fd: fd)
        guard fsync(fd) == 0, rename(temp.path, url.path) == 0 else { throw TelemetryFailure.storage }
        let dir = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { throw TelemetryFailure.storage }; defer { close(dir) }
        guard fsync(dir) == 0 else { throw TelemetryFailure.storage }
    }
}
