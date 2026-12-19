import Darwin
import Foundation
import os

struct PerformanceResourceSample: Codable, Equatable, Sendable {
    var physFootprintBytes: UInt64
    var selfUserCPUMS: Double
    var selfSystemCPUMS: Double
    var childrenUserCPUMS: Double
    var childrenSystemCPUMS: Double

    var physFootprintMB: Double { Double(physFootprintBytes) / (1024.0 * 1024.0) }
    var selfTotalCPUMS: Double { selfUserCPUMS + selfSystemCPUMS }
    var childrenTotalCPUMS: Double { childrenUserCPUMS + childrenSystemCPUMS }

    static func capture() -> Self {
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        let footprint: UInt64 = kr == KERN_SUCCESS ? UInt64(vmInfo.phys_footprint) : 0

        func ms(_ tv: timeval) -> Double {
            Double(tv.tv_sec) * 1_000.0 + Double(tv.tv_usec) / 1_000.0
        }
        var selfUsage = rusage()
        _ = getrusage(RUSAGE_SELF, &selfUsage)
        var childUsage = rusage()
        _ = getrusage(RUSAGE_CHILDREN, &childUsage)

        return Self(
            physFootprintBytes: footprint,
            selfUserCPUMS: ms(selfUsage.ru_utime),
            selfSystemCPUMS: ms(selfUsage.ru_stime),
            childrenUserCPUMS: ms(childUsage.ru_utime),
            childrenSystemCPUMS: ms(childUsage.ru_stime)
        )
    }
}

enum PerformanceAnomalyKind: String, Codable, CaseIterable, Sendable {
    case slowRefresh
    case highCPU
    case highMemory
    case mainThreadHitch
}

struct PerformanceRefreshSample: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var recordedAt: Date
    var reason: String
    var refreshMode: String
    var updateMode: String
    var succeeded: Bool
    var sessionCount: Int
    var durationMS: Double
    var selfCPUMS: Double
    var childrenCPUMS: Double
    var footprintMB: Double
    var footprintDeltaMB: Double
    var maxMainHitchMS: Double
    var subprocessCount: Int
    var subprocessDurationMS: Double
    var accountingDurationMS: Double
    var accountingCacheHits: Int
    var accountingCacheMisses: Int
    var anomalies: [PerformanceAnomalyKind]
    var sanitizedMainFrames: [String]
}

struct PerformanceWatchdogSummary: Equatable, Sendable {
    var currentFootprintMB: Double
    var sampleCount: Int
    var anomalyCount: Int
    var lastSample: PerformanceRefreshSample?
}

struct PerformanceWatchdogReport: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var exportedAt: Date
    var appVersion: String
    var currentFootprintMB: Double
    var cumulativeSelfCPUMS: Double
    var cumulativeChildrenCPUMS: Double
    var thresholds: Thresholds
    var recentRefreshes: [PerformanceRefreshSample]
    var anomalies: [PerformanceRefreshSample]

    struct Thresholds: Codable, Equatable, Sendable {
        var slowRefreshMS: Double
        var highCPUMS: Double
        var highMemoryMB: Double
        var mainThreadHitchMS: Double
    }
}

/// Lightweight, privacy-preserving runtime profiler and anomaly watchdog.
/// Retains bounded numeric metrics only — never paths, session IDs, models, or chat text.
final class PerformanceWatchdog: @unchecked Sendable {
    static let shared = PerformanceWatchdog(
        persistenceURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LLMUsage/Diagnostics/performance-watchdog-v1.json")
    )

    struct Thresholds: Sendable {
        var slowRefreshMS: Double = 1_500
        var highCPUMS: Double = 1_000
        var highMemoryMB: Double = 250
        var mainThreadHitchMS: Double = 250
    }

    private struct ActiveCycle {
        var id: UUID
        var signpost: OSSignpostIntervalState
        var startedAt: UInt64
        var startResources: PerformanceResourceSample
        var reason: String
        var refreshMode: String
        var updateMode: String
        var persist: Bool
        var subprocessCount = 0
        var subprocessDurationMS = 0.0
        var accountingDurationMS = 0.0
        var accountingCacheHits = 0
        var accountingCacheMisses = 0
        var maxMainHitchMS = 0.0
        var sanitizedFrames: [String] = []
    }

    private struct PersistedStore: Codable {
        var schemaVersion = 1
        var updatedAt: Date
        var anomalies: [PerformanceRefreshSample]
    }

    let signposter = OSSignposter(subsystem: "local.ClaudeUsage", category: "Performance")
    private let logger = Logger(subsystem: "local.ClaudeUsage", category: "Performance")
    private let lock = NSLock()
    private let persistenceQueue = DispatchQueue(label: "local.ClaudeUsage.PerformanceWatchdog.persist", qos: .utility)
    private let probeQueue = DispatchQueue(label: "local.ClaudeUsage.PerformanceWatchdog.probe", qos: .utility)
    private let persistenceURL: URL?
    private let maxRecentSamples: Int
    private let maxAnomalies: Int
    private let maxFileBytes = 128 * 1024
    let thresholds: Thresholds

    private var activeCycles: [UUID: ActiveCycle] = [:]
    private var recentRefreshes: [PerformanceRefreshSample] = []
    private var anomalies: [PerformanceRefreshSample] = []
    private var loadedPersistedAnomalies = false
    private var probeTimer: DispatchSourceTimer?
    private var probeInFlight = false

    init(persistenceURL: URL? = nil, thresholds: Thresholds = .init(), maxRecentSamples: Int = 32, maxAnomalies: Int = 16) {
        self.persistenceURL = persistenceURL
        self.thresholds = thresholds
        self.maxRecentSamples = maxRecentSamples
        self.maxAnomalies = maxAnomalies
    }

    static func monotonicMS(since startNanoseconds: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= startNanoseconds ? Double(now - startNanoseconds) / 1_000_000.0 : 0
    }

    /// Strips any path segments or non-symbol characters from stack frames so
    /// personal home directories, usernames, or runtime arguments can never appear.
    static func sanitizeStackFrames(_ rawSymbols: [String], limit: Int = 12) -> [String] {
        var output: [String] = []
        output.reserveCapacity(min(rawSymbols.count, limit))
        for line in rawSymbols.prefix(limit) {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 4, let addrIdx = tokens.firstIndex(where: { $0.hasPrefix("0x") }), addrIdx >= 1 else {
                continue
            }
            let imageBasename = (tokens[1..<addrIdx].joined(separator: " ") as NSString).lastPathComponent
            let symbolTail = tokens[(addrIdx + 1)...].joined(separator: " ")
            let combined = "\(imageBasename) \(symbolTail)"
            let safeScalars = combined.unicodeScalars.map { scalar -> Character in
                let v = scalar.value
                let allowed = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                    || v == 32 || v == 43 || v == 45 || v == 46 || v == 58 || v == 60 || v == 62 || v == 95 || v == 36
                return allowed ? Character(scalar) : "?"
            }
            let cleaned = String(safeScalars.prefix(160))
            if !cleaned.isEmpty { output.append(cleaned) }
        }
        return output
    }

    func beginRefresh(refreshMode: String, updateMode: String, reason: String, persist: Bool) -> UUID {
        let id = UUID()
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval("RefreshCycle", id: signpostID)
        let cycle = ActiveCycle(
            id: id,
            signpost: interval,
            startedAt: DispatchTime.now().uptimeNanoseconds,
            startResources: .capture(),
            reason: Self.safeToken(reason),
            refreshMode: Self.safeToken(refreshMode),
            updateMode: Self.safeToken(updateMode),
            persist: persist
        )
        lock.lock()
        ensurePersistedLoadedLocked(allowDisk: persist)
        activeCycles[id] = cycle
        let shouldStartProbe = probeTimer == nil
        lock.unlock()
        if shouldStartProbe { startMainThreadProbe() }
        return id
    }

    func endRefresh(_ id: UUID, succeeded: Bool, sessionCount: Int) {
        let endResources = PerformanceResourceSample.capture()
        lock.lock()
        guard let cycle = activeCycles.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let noMoreActive = activeCycles.isEmpty
        let durationMS = Self.monotonicMS(since: cycle.startedAt)
        let selfCPUMS = max(0, endResources.selfTotalCPUMS - cycle.startResources.selfTotalCPUMS)
        let childCPUMS = max(0, endResources.childrenTotalCPUMS - cycle.startResources.childrenTotalCPUMS)
        let footprintMB = endResources.physFootprintMB
        let deltaMB = footprintMB - cycle.startResources.physFootprintMB

        var detected: [PerformanceAnomalyKind] = []
        if durationMS >= thresholds.slowRefreshMS { detected.append(.slowRefresh) }
        if selfCPUMS + childCPUMS >= thresholds.highCPUMS { detected.append(.highCPU) }
        if footprintMB >= thresholds.highMemoryMB { detected.append(.highMemory) }
        if cycle.maxMainHitchMS >= thresholds.mainThreadHitchMS { detected.append(.mainThreadHitch) }

        let sample = PerformanceRefreshSample(
            id: cycle.id,
            recordedAt: Date(),
            reason: cycle.reason,
            refreshMode: cycle.refreshMode,
            updateMode: cycle.updateMode,
            succeeded: succeeded,
            sessionCount: max(0, sessionCount),
            durationMS: (durationMS * 100).rounded() / 100,
            selfCPUMS: (selfCPUMS * 100).rounded() / 100,
            childrenCPUMS: (childCPUMS * 100).rounded() / 100,
            footprintMB: (footprintMB * 100).rounded() / 100,
            footprintDeltaMB: (deltaMB * 100).rounded() / 100,
            maxMainHitchMS: (cycle.maxMainHitchMS * 100).rounded() / 100,
            subprocessCount: cycle.subprocessCount,
            subprocessDurationMS: (cycle.subprocessDurationMS * 100).rounded() / 100,
            accountingDurationMS: (cycle.accountingDurationMS * 100).rounded() / 100,
            accountingCacheHits: cycle.accountingCacheHits,
            accountingCacheMisses: cycle.accountingCacheMisses,
            anomalies: detected,
            sanitizedMainFrames: detected.contains(.mainThreadHitch) ? cycle.sanitizedFrames : []
        )

        recentRefreshes.append(sample)
        if recentRefreshes.count > maxRecentSamples {
            recentRefreshes.removeFirst(recentRefreshes.count - maxRecentSamples)
        }
        var snapshotToPersist: [PerformanceRefreshSample]?
        if !detected.isEmpty {
            anomalies.append(sample)
            if anomalies.count > maxAnomalies {
                anomalies.removeFirst(anomalies.count - maxAnomalies)
            }
            if cycle.persist { snapshotToPersist = anomalies }
        }
        lock.unlock()

        signposter.endInterval("RefreshCycle", cycle.signpost)
        if noMoreActive { stopMainThreadProbe() }

        if !detected.isEmpty {
            let kinds = detected.map(\.rawValue).joined(separator: ",")
            logger.notice("Performance anomaly [\(kinds, privacy: .public)]: duration=\(sample.durationMS, privacy: .public)ms cpu=\(sample.selfCPUMS + sample.childrenCPUMS, privacy: .public)ms mem=\(sample.footprintMB, privacy: .public)MB hitch=\(sample.maxMainHitchMS, privacy: .public)ms")
        }
        if let snapshotToPersist, let url = persistenceURL {
            persistenceQueue.async { [maxFileBytes] in
                Self.writePersisted(anomalies: snapshotToPersist, to: url, maxBytes: maxFileBytes)
            }
        }
    }

    func recordSubprocess(durationMS: Double) {
        lock.lock(); defer { lock.unlock() }
        for key in activeCycles.keys {
            activeCycles[key]?.subprocessCount += 1
            activeCycles[key]?.subprocessDurationMS += max(0, durationMS)
        }
    }

    func recordAccounting(durationMS: Double, cacheHits: Int, cacheMisses: Int) {
        lock.lock(); defer { lock.unlock() }
        for key in activeCycles.keys {
            activeCycles[key]?.accountingDurationMS += max(0, durationMS)
            activeCycles[key]?.accountingCacheHits += max(0, cacheHits)
            activeCycles[key]?.accountingCacheMisses += max(0, cacheMisses)
        }
    }

    func recordMainThreadLatency(ms: Double, rawCallStack: [String] = []) {
        guard ms > 0 else { return }
        let frames = ms >= thresholds.mainThreadHitchMS ? Self.sanitizeStackFrames(rawCallStack) : []
        lock.lock(); defer { lock.unlock() }
        for key in activeCycles.keys where ms > (activeCycles[key]?.maxMainHitchMS ?? 0) {
            activeCycles[key]?.maxMainHitchMS = ms
            if !frames.isEmpty { activeCycles[key]?.sanitizedFrames = frames }
        }
    }

    func summary(allowDiskLoad: Bool = false) -> PerformanceWatchdogSummary {
        let currentMB = (PerformanceResourceSample.capture().physFootprintMB * 10).rounded() / 10
        lock.lock()
        ensurePersistedLoadedLocked(allowDisk: allowDiskLoad)
        let result = PerformanceWatchdogSummary(
            currentFootprintMB: currentMB,
            sampleCount: recentRefreshes.count,
            anomalyCount: anomalies.count,
            lastSample: recentRefreshes.last
        )
        lock.unlock()
        return result
    }

    func report(appVersion: String, allowDiskLoad: Bool = false) -> PerformanceWatchdogReport {
        let resources = PerformanceResourceSample.capture()
        lock.lock()
        ensurePersistedLoadedLocked(allowDisk: allowDiskLoad)
        let recent = recentRefreshes
        let recordedAnomalies = anomalies
        lock.unlock()
        return PerformanceWatchdogReport(
            exportedAt: Date(),
            appVersion: Self.safeToken(appVersion),
            currentFootprintMB: (resources.physFootprintMB * 100).rounded() / 100,
            cumulativeSelfCPUMS: (resources.selfTotalCPUMS * 100).rounded() / 100,
            cumulativeChildrenCPUMS: (resources.childrenTotalCPUMS * 100).rounded() / 100,
            thresholds: .init(
                slowRefreshMS: thresholds.slowRefreshMS,
                highCPUMS: thresholds.highCPUMS,
                highMemoryMB: thresholds.highMemoryMB,
                mainThreadHitchMS: thresholds.mainThreadHitchMS
            ),
            recentRefreshes: recent,
            anomalies: recordedAnomalies
        )
    }

    func exportJSON(appVersion: String, allowDiskLoad: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report(appVersion: appVersion, allowDiskLoad: allowDiskLoad))
    }

    func reset(clearDisk: Bool = false) {
        lock.lock()
        recentRefreshes.removeAll()
        anomalies.removeAll()
        loadedPersistedAnomalies = true
        lock.unlock()
        if clearDisk, let url = persistenceURL {
            persistenceQueue.async {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func ensurePersistedLoadedLocked(allowDisk: Bool) {
        guard !loadedPersistedAnomalies, allowDisk, let url = persistenceURL else { return }
        loadedPersistedAnomalies = true
        guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let saved = try? decoder.decode(PersistedStore.self, from: data), saved.schemaVersion == 1 {
            anomalies = Array(saved.anomalies.suffix(maxAnomalies))
        }
    }

    private static func writePersisted(anomalies: [PerformanceRefreshSample], to url: URL, maxBytes: Int) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var slice = anomalies
            while !slice.isEmpty {
                let data = try encoder.encode(PersistedStore(updatedAt: Date(), anomalies: slice))
                if data.count <= maxBytes {
                    let temp = dir.appendingPathComponent(".watchdog-\(UUID().uuidString).tmp")
                    try data.write(to: temp, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
                    _ = try fm.replaceItemAt(url, withItemAt: temp)
                    return
                }
                slice.removeFirst()
            }
        } catch { }
    }

    private func startMainThreadProbe() {
        probeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard !self.activeCycles.isEmpty, self.probeTimer == nil else {
                self.lock.unlock()
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: self.probeQueue)
            timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(200), leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                self?.dispatchMainProbe()
            }
            self.probeTimer = timer
            self.lock.unlock()
            timer.resume()
        }
    }

    private func stopMainThreadProbe() {
        probeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.activeCycles.isEmpty, let timer = self.probeTimer else {
                self.lock.unlock()
                return
            }
            self.probeTimer = nil
            self.lock.unlock()
            timer.cancel()
        }
    }

    private func dispatchMainProbe() {
        lock.lock()
        guard !activeCycles.isEmpty, !probeInFlight else {
            lock.unlock()
            return
        }
        probeInFlight = true
        lock.unlock()

        let dispatchedAt = DispatchTime.now().uptimeNanoseconds
        let threshold = thresholds.mainThreadHitchMS
        DispatchQueue.main.async { [weak self] in
            let latency = Self.monotonicMS(since: dispatchedAt)
            let stack = latency >= threshold ? Thread.callStackSymbols : []
            guard let self else { return }
            self.lock.lock()
            self.probeInFlight = false
            self.lock.unlock()
            self.recordMainThreadLatency(ms: latency, rawCallStack: stack)
        }
    }

    private static func safeToken(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                || v == 45 || v == 46 || v == 95
        }
        return String(String.UnicodeScalarView(filtered).prefix(32))
    }
}
