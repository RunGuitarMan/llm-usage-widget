import Foundation
import Darwin

struct ProcessOutput: Sendable {
    var stdout: Data
    var stderr: String
}

private final class ProcessExecution: @unchecked Sendable {
    private static let monitorQueue = DispatchQueue(label: "LLMUsage.process-monitor", qos: .utility, attributes: .concurrent)

    private let lock = NSLock()
    private let timeout: TimeInterval
    private let maximumBytes: Int
    private var continuation: CheckedContinuation<ProcessOutput, Error>?
    private var timer: DispatchSourceTimer?
    private var process: Process?
    private var processGroup: pid_t?
    private var directory: URL?
    private var outputURL: URL?
    private var errorURL: URL?
    private var outputHandle: FileHandle?
    private var errorHandle: FileHandle?
    private var failure: Error?
    private var completed = false
    private var cancelledBeforeStart = false

    init(timeout: TimeInterval, maximumBytes: Int) {
        self.timeout = timeout
        self.maximumBytes = maximumBytes
    }

    func start(executable: URL, arguments: [String], environment: [String: String]?,
               continuation: CheckedContinuation<ProcessOutput, Error>) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("llmusage-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let outputURL = directory.appendingPathComponent("stdout")
            let errorURL = directory.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            FileManager.default.createFile(atPath: errorURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let output = try FileHandle(forWritingTo: outputURL)
            let error = try FileHandle(forWritingTo: errorURL)

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment ?? ProcessRunner.environment(for: executable)
            process.standardInput = FileHandle.nullDevice
            // Files, rather than undrained pipes, avoid deadlocks with verbose CLI output.
            process.standardOutput = output
            process.standardError = error
            process.terminationHandler = { [weak self] proc in
                self?.handleTermination(proc)
            }

            lock.lock()
            self.continuation = continuation
            self.directory = directory
            self.outputURL = outputURL
            self.errorURL = errorURL
            self.outputHandle = output
            self.errorHandle = error
            self.process = process
            if cancelledBeforeStart {
                self.completed = true
                self.continuation = nil
                lock.unlock()
                cleanupFiles()
                continuation.resume(throwing: CancellationError())
                return
            }
            lock.unlock()

            do {
                try process.run()
            } catch {
                lock.lock()
                let pending = self.completed ? nil : self.continuation
                self.completed = true
                self.continuation = nil
                lock.unlock()
                cleanupFiles()
                pending?.resume(throwing: UsageError.processFailed(-1, error.localizedDescription))
                return
            }

            let pid = process.processIdentifier
            let pgid: pid_t? = (pid > 0 && getpgid(pid) == pid) ? pid : nil
            let start = ProcessInfo.processInfo.systemUptime
            let timer = DispatchSource.makeTimerSource(queue: Self.monitorQueue)
            timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40), leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in
                self?.pollLimits(start: start)
            }

            var shouldCancelImmediately = false
            lock.lock()
            self.processGroup = pgid
            if self.completed {
                lock.unlock()
                timer.cancel()
                return
            }
            if self.cancelledBeforeStart {
                shouldCancelImmediately = true
            } else {
                self.timer = timer
                timer.resume()
            }
            lock.unlock()

            if shouldCancelImmediately {
                timer.cancel()
                abort(with: CancellationError())
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            continuation.resume(throwing: error)
        }
    }

    func cancel() {
        var shouldAbort = false
        lock.lock()
        cancelledBeforeStart = true
        if process != nil && !completed {
            shouldAbort = true
        }
        lock.unlock()
        if shouldAbort {
            abort(with: CancellationError())
        }
    }

    private func pollLimits(start: TimeInterval) {
        lock.lock()
        if completed || failure != nil {
            lock.unlock()
            return
        }
        let outURL = outputURL
        let errURL = errorURL
        lock.unlock()

        if ProcessInfo.processInfo.systemUptime - start > timeout {
            abort(with: UsageError.timedOut)
            return
        }
        let outputSize = (outURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }) ?? 0
        let errorSize = (errURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }) ?? 0
        if outputSize + errorSize > maximumBytes {
            abort(with: UsageError.outputTooLarge)
        }
    }

    private func abort(with error: Error) {
        let proc: Process?
        let pgid: pid_t?
        let activeTimer: DispatchSourceTimer?
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        if failure == nil || error is CancellationError {
            if failure == nil { failure = error }
        }
        proc = process
        pgid = processGroup
        activeTimer = timer
        timer = nil
        lock.unlock()

        activeTimer?.cancel()
        guard let proc else { return }
        if proc.isRunning { proc.terminate() }
        let pid = proc.processIdentifier
        // terminate() signals the group, but a wrapper or child can ignore SIGTERM.
        // Escalate the isolated group if it is still alive after 0.5s.
        Self.monitorQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            if let self {
                self.lock.lock()
                let done = self.completed
                self.lock.unlock()
                if done { return }
            }
            if let pgid { kill(-pgid, SIGKILL) }
            else if pid > 0 { kill(pid, SIGKILL) }
        }
    }

    private func handleTermination(_ proc: Process) {
        let pending: CheckedContinuation<ProcessOutput, Error>?
        let recordedFailure: Error?
        let pgid: pid_t?
        let activeTimer: DispatchSourceTimer?
        let outURL: URL?
        let errURL: URL?

        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        pending = continuation
        continuation = nil
        recordedFailure = failure ?? (cancelledBeforeStart ? CancellationError() : nil)
        pgid = processGroup
        activeTimer = timer
        timer = nil
        outURL = outputURL
        errURL = errorURL
        lock.unlock()

        activeTimer?.cancel()
        defer { cleanupFiles() }

        if let recordedFailure {
            // Ensure descendants left behind by an exited wrapper are also reaped.
            if let pgid { kill(-pgid, SIGKILL) }
            pending?.resume(throwing: recordedFailure)
            return
        }

        do {
            try? outputHandle?.close(); outputHandle = nil
            try? errorHandle?.close(); errorHandle = nil
            guard let outURL, let errURL else { throw UsageError.processFailed(-1, "Missing process output") }
            let errorReader = try FileHandle(forReadingFrom: errURL)
            defer { try? errorReader.close() }
            let stderr = String(decoding: try errorReader.read(upToCount: 16_384) ?? Data(), as: UTF8.self)
            guard proc.terminationStatus == 0 else {
                throw UsageError.processFailed(proc.terminationStatus, stderr)
            }
            let size = try outURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maximumBytes else { throw UsageError.outputTooLarge }
            let data = try Data(contentsOf: outURL)
            guard data.count <= maximumBytes else { throw UsageError.outputTooLarge }
            pending?.resume(returning: .init(stdout: data, stderr: stderr))
        } catch {
            pending?.resume(throwing: error)
        }
    }

    private func cleanupFiles() {
        try? outputHandle?.close(); outputHandle = nil
        try? errorHandle?.close(); errorHandle = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
            self.directory = nil
        }
    }
}

struct ProcessRunner: Sendable {
    var timeout: TimeInterval = 60
    var maximumBytes = 32 * 1_024 * 1_024

    func run(executable: URL, arguments: [String], environment: [String: String]? = nil) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let signpost = PerformanceWatchdog.shared.signposter.beginInterval("CCUsageCLI")
        defer {
            PerformanceWatchdog.shared.signposter.endInterval("CCUsageCLI", signpost)
            PerformanceWatchdog.shared.recordSubprocess(durationMS: PerformanceWatchdog.monotonicMS(since: startedAt))
        }
        let execution = ProcessExecution(timeout: timeout, maximumBytes: maximumBytes)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                execution.start(executable: executable, arguments: arguments, environment: environment, continuation: continuation)
            }
        }, onCancel: {
            execution.cancel()
        })
    }

    static func environment(for executable: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // GUI apps have a minimal PATH. In particular, npm's #!/usr/bin/env node must resolve.
        let paths = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                     "\(home)/.local/bin", "\(home)/.bun/bin", "\(home)/.volta/bin", "/usr/bin", "/bin"]
        environment["PATH"] = (paths + [environment["PATH"] ?? ""]).joined(separator: ":")
        environment["NO_COLOR"] = "1"
        return environment
    }
}

actor CCUsageExecutableResolver {
    private var cached: URL?
    private var attemptedShell = false

    func resolve(customPath: String, force: Bool = false) async throws -> URL {
        if !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let path = (customPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), isExecutable(path) else { throw UsageError.invalidPath(path) }
            return URL(fileURLWithPath: path)
        }
        if force { cached = nil; attemptedShell = false }
        if let cached, isExecutable(cached.path) { return cached }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["/opt/homebrew/bin/ccusage", "/usr/local/bin/ccusage", "\(home)/.local/bin/ccusage",
                          "\(home)/.bun/bin/ccusage", "\(home)/.npm-global/bin/ccusage", "\(home)/.volta/bin/ccusage",
                          "\(home)/Library/pnpm/ccusage"]
        let nvm = URL(fileURLWithPath: "\(home)/.nvm/versions/node")
        let versions = (try? FileManager.default.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil)) ?? []
        candidates += versions.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
            .map { $0.appendingPathComponent("bin/ccusage").path }
        candidates += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { String($0) + "/ccusage" }
        if let path = candidates.first(where: isExecutable) {
            let result = URL(fileURLWithPath: path)
            cached = result
            return result
        }
        if !attemptedShell {
            attemptedShell = true
            // Fixed script only. User input never enters a shell command string.
            let output = try? await ProcessRunner(timeout: 5).run(executable: URL(fileURLWithPath: "/bin/zsh"),
                                                                 arguments: ["-lc", "command -v ccusage"])
            let lines = output.map { String(decoding: $0.stdout, as: UTF8.self).split(separator: "\n") } ?? []
            if let path = lines.map(String.init).last(where: { $0.hasPrefix("/") && isExecutable($0) }) {
                let result = URL(fileURLWithPath: path)
                cached = result
                return result
            }
        }
        throw UsageError.missingExecutable
    }

    private func isExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
}

struct CLIDiagnostics: Sendable {
    var path: String
    var version: String
}

protocol CCUsageServing: Sendable {
    var engineID: String? { get }
    func fetch(day: UsageDay, customPath: String, mode: UsageUpdateMode) async throws -> UsageSnapshot
    func fetch(day: UsageDay, customPath: String, mode: UsageUpdateMode, customPricing: CustomPricingPolicy) async throws -> UsageSnapshot
    func diagnose(customPath: String, forceDetect: Bool) async throws -> CLIDiagnostics
}

extension CCUsageServing {
    var engineID: String? { nil }
    func fetch(day: UsageDay, customPath: String, mode: UsageUpdateMode, customPricing: CustomPricingPolicy) async throws -> UsageSnapshot {
        try await fetch(day: day, customPath: customPath, mode: mode)
    }
}

struct CCUsageService: CCUsageServing {
    var runtime: CCUsageRuntime? = .shared
    var engineID: String? { runtime == nil ? nil : CCUsageManifest.bundled?.engineID }
    let resolver = CCUsageExecutableResolver()
    let runner = ProcessRunner()
    var pricing: any ClaudePricingProviding = ClaudePricingCache.sharedTranscript
    var pricingArchive = TranscriptPricingArchive()
    // Test seam for isolated real-helper checks; production inherits its runtime environment.
    var environment: [String: String]?
    var telemetryStore: ClaudeTelemetryStore?
    var includeNessy: Bool? = nil

    private var shouldReadNessy: Bool {
        includeNessy ?? (runtime != nil || environment != nil)
    }

    private func executionEnvironment(for executable: URL) -> [String: String] {
        environment ?? (runtime == nil ? ProcessRunner.environment(for: executable) : CCUsageRuntime.environment())
    }

    static func arguments(for day: UsageDay, report: CCUsageDecoder.Report) -> [String] {
        // Explicitly override offline defaults in the user's ccusage config.
        // Cached transcript-model overrides survive network failures; the CLI
        // still owns calculation rules and fallback model pricing.
        let command = report == .claude ? ["claude", "session", "--json"] : ["session", "--json", "--all"]
        return command + ["--since", day.key, "--until", day.key,
                          "--timezone", day.timezone, "--mode", "calculate", "--order", "desc", "--no-offline"]
    }
    func fetch(day: UsageDay, customPath: String, mode: UsageUpdateMode = .claudeOnly) async throws -> UsageSnapshot {
        try await fetch(day: day, customPath: customPath, mode: mode, customPricing: .default)
    }

    func fetch(day: UsageDay, customPath: String, mode: UsageUpdateMode = .claudeOnly,
               customPricing: CustomPricingPolicy) async throws -> UsageSnapshot {
        if let runtime {
            return try await runtime.withExecutable { executable in
                try await fetch(day: day, mode: mode, customPricing: customPricing, executable: executable)
            }
        }
        return try await fetch(day: day, mode: mode, customPricing: customPricing,
                               executable: try await resolver.resolve(customPath: customPath))
    }

    private func fetch(day: UsageDay, mode: UsageUpdateMode, customPricing: CustomPricingPolicy, executable: URL) async throws -> UsageSnapshot {
        let prices = try await pricing.refresh()
        try Task.checkCancellation()
        let configurationDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("llmusage-pricing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: configurationDirectory) }
        var pricingArguments: [String] = []
        let baseEnvironment = executionEnvironment(for: executable)
        let nessyTask: Task<(sessions: [UsageSession], discoveredModels: Set<String>), Error>? =
            (mode == .allAgents && shouldReadNessy) ? Task {
                try await NessyUsageService.fetchSessions(
                    day: day,
                    environment: baseEnvironment,
                    customPricing: customPricing,
                    catalogPrices: prices
                )
            } : nil
        defer { nessyTask?.cancel() }
        let nessyResult = try await nessyTask?.value
        let candidateModels = nessyResult?.discoveredModels ?? []
        let contents = try CCUsagePricingConfiguration.contents(
            prices: prices,
            customPricing: customPricing,
            candidateModels: candidateModels,
            environment: baseEnvironment
        )
        var pricingKey = try? pricingArchive.save(
            configuration: contents,
            customPricing: customPricing,
            catalogPrices: prices,
            environment: baseEnvironment,
            engineID: engineID
        )
        if !prices.isEmpty || customPricing.hasExplicitOverrides {
            try FileManager.default.createDirectory(at: configurationDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let configuration = configurationDirectory.appendingPathComponent("ccusage.json")
            try contents.write(to: configuration, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configuration.path)
            pricingArguments = ["--config", configuration.path]
        }
        let extraArguments = pricingArguments
        var telemetryEvents: [String: [ClaudeTelemetryEvent]] = [:]
        var telemetryFailed = false
        if let store = telemetryStore ?? (runtime == nil ? nil : .shared) {
            do { telemetryEvents = try await store.eventsForAccounting(on: day) }
            catch is CancellationError { throw CancellationError() }
            catch { telemetryFailed = true }
        }
        let accounting = ClaudeAccountingService(environment: baseEnvironment,
            telemetryEvents: telemetryEvents, telemetryFailed: telemetryFailed)
        async let claude = fetchReport(.claude, day: day, executable: executable, extraArguments: extraArguments, environment: baseEnvironment)
        guard mode == .allAgents else {
            let focused = try await claude
            let expandedContents = try expandedConfigurationIfNeeded(
                baseContents: contents,
                sessions: focused.sessions,
                knownCandidates: candidateModels,
                prices: prices,
                customPricing: customPricing,
                environment: baseEnvironment,
                pricingKey: &pricingKey
            )
            var result = try await accounting.reconcile(focused, executable: executable, configuration: expandedContents, pricingKey: pricingKey)
            result = customPricing.applying(to: result)
            result.pricingKey = pricingKey
            return result
        }

        // The unified command otherwise loads every historical Claude transcript
        // without `--since` file pruning, only for its Claude rows to be replaced
        // by `focused` below. Point its Claude root to an empty directory while
        // preserving any discovered user ccusage.json options.
        let emptyClaude = configurationDirectory.appendingPathComponent("empty-claude", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyClaude.appendingPathComponent("projects", isDirectory: true),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if pricingArguments.isEmpty {
            let config = emptyClaude.appendingPathComponent("ccusage.json")
            try contents.write(to: config, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        }
        var unifiedEnvironment = baseEnvironment
        unifiedEnvironment["CLAUDE_CONFIG_DIR"] = emptyClaude.path
        let isolatedUnifiedEnvironment = unifiedEnvironment

        async let unified = fetchReport(.unified, day: day, executable: executable, extraArguments: extraArguments, environment: isolatedUnifiedEnvironment)
        let (rawFocused, combined) = try await (claude, unified)
        let expandedContents = try expandedConfigurationIfNeeded(
            baseContents: contents,
            sessions: rawFocused.sessions + combined.sessions,
            knownCandidates: candidateModels,
            prices: prices,
            customPricing: customPricing,
            environment: baseEnvironment,
            pricingKey: &pricingKey
        )
        let focused = customPricing.applying(
            to: try await accounting.reconcile(rawFocused, executable: executable, configuration: expandedContents, pricingKey: pricingKey)
        )
        let adjustedCombined = customPricing.applying(to: combined)
        // ccusage 20.0.24/26 filters whole Claude sessions by lastActivity in the
        // unified report. The focused command filters entries before summing.
        // Always replace Claude, including when its focused report is empty.
        let nessySessions = nessyResult?.sessions ?? []
        let sessions = adjustedCombined.sessions.filter { $0.sourceID != "claude" && $0.sourceID != "nessy" }
            + focused.sessions
            + nessySessions
        guard sessions.count <= 100_000 else { throw UsageError.outputTooLarge }
        return .init(generatedAt: Date(), day: day, sessions: sessions, pricingKey: pricingKey)
    }

    private func expandedConfigurationIfNeeded(
        baseContents: Data,
        sessions: [UsageSession],
        knownCandidates: Set<String>,
        prices: ClaudePricingOverrides,
        customPricing: CustomPricingPolicy,
        environment: [String: String],
        pricingKey: inout String?
    ) throws -> Data {
        var discovered = Set<String>()
        for session in sessions {
            for model in session.models + session.modelBreakdowns.map(\.id) where !model.isEmpty {
                if customPricing.tariff(for: model) != nil && !knownCandidates.contains(model) {
                    discovered.insert(model)
                }
            }
        }
        guard !discovered.isEmpty else { return baseContents }
        let allCandidates = knownCandidates.union(discovered)
        let updated = try CCUsagePricingConfiguration.contents(
            prices: prices,
            customPricing: customPricing,
            candidateModels: allCandidates,
            environment: environment
        )
        pricingKey = try? pricingArchive.save(
            configuration: updated,
            customPricing: customPricing,
            catalogPrices: prices,
            environment: environment,
            engineID: engineID
        )
        return updated
    }
    private func fetchReport(_ report: CCUsageDecoder.Report, day: UsageDay, executable: URL, extraArguments: [String], environment: [String: String]) async throws -> UsageSnapshot {
        let result = try await runner.run(executable: executable, arguments: Self.arguments(for: day, report: report) + extraArguments, environment: environment)
        return try CCUsageDecoder.decode(result.stdout, day: day, report: report)
    }
    func diagnose(customPath: String, forceDetect: Bool = false) async throws -> CLIDiagnostics {
        if let runtime {
            return try await runtime.withExecutable { executable in
                .init(path: executable.path, version: "ccusage " + (CCUsageManifest.bundled?.version ?? ""))
            }
        }
        let executable = try await resolver.resolve(customPath: customPath, force: forceDetect)
        let result = try await ProcessRunner(timeout: 10).run(executable: executable, arguments: ["--version"])
        return .init(path: executable.path, version: String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
