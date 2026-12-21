import Foundation
import SQLite3

enum TranscriptError: LocalizedError {
    case unavailable(String), tooLarge, unreadable(String)
    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .unreadable(let message): return message
        case .tooLarge: return L10n.text("История слишком велика для открытия целиком (более 256 МБ). Выберите отдельный файл или откройте журнал в редакторе.")
        }
    }
}

struct TranscriptSource: Sendable {
    var variable: String
    var paths: [String]
    static let all: [String: TranscriptSource] = [
        "codex": .init(variable: "CODEX_HOME", paths: [".codex"]),
        "claude": .init(variable: "CLAUDE_CONFIG_DIR", paths: [".claude", ".config/claude"]),
        "gemini": .init(variable: "GEMINI_DATA_DIR", paths: [".gemini/tmp"]),
        "opencode": .init(variable: "OPENCODE_DATA_DIR", paths: [".local/share/opencode"]),
        "amp": .init(variable: "AMP_DATA_DIR", paths: [".local/share/amp"]),
        "droid": .init(variable: "DROID_SESSIONS_DIR", paths: [".factory/sessions"]),
        "codebuff": .init(variable: "CODEBUFF_DATA_DIR", paths: [".config/manicode", ".config/manicode-dev", ".config/manicode-staging"]),
        "hermes": .init(variable: "HERMES_HOME", paths: [".hermes"]),
        "pi": .init(variable: "PI_AGENT_DIR", paths: [".pi/agent/sessions"]),
        "goose": .init(variable: "GOOSE_PATH_ROOT", paths: [".local/share/goose", "Library/Application Support/goose", ".local/share/Block/goose"]),
        "kilo": .init(variable: "KILO_DATA_DIR", paths: [".local/share/kilo"]),
        "copilot": .init(variable: "COPILOT_HOME", paths: [".copilot"]),
        "antigravity": .init(variable: "ANTIGRAVITY_DATA_DIR", paths: [".gemini/antigravity", ".gemini/antigravity-cli", ".gemini/antigravity-ide", ".gemini/antigravity-backup", ".config/antigravity"]),
        "kimi": .init(variable: "KIMI_DATA_DIR", paths: [".kimi", ".kimi-code"]),
        "qwen": .init(variable: "QWEN_DATA_DIR", paths: [".qwen"]),
        "nessy": .init(variable: "NESSY_DATA_DIR", paths: [".nessy"]),
        "openclaw": .init(variable: "OPENCLAW_DIR", paths: [".openclaw", ".clawdbot", ".moltbot", ".moldbot"]),
        "grok": .init(variable: "GROK_HOME", paths: [".grok"]),
        "zcode": .init(variable: "ZCODE_HOME", paths: [".zcode"])
    ]
}

struct TranscriptService: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var environment = ProcessInfo.processInfo.environment
    static let maximumBytes = 256 * 1024 * 1024
    var byteLimit = Self.maximumBytes

    func load(session: UsageSession, file: URL? = nil) async throws -> SessionTranscript {
        let task = Task.detached(priority: .userInitiated) {
            var transcript = try read(session: session, file: file)
            transcript.imported = file != nil
            var parent: SessionTranscript?
            if session.sourceID == "codex", let parentID = TranscriptUsageParser.parentID(transcript), parentID != session.rawID {
                var parentSession = session
                parentSession.originalID = parentID
                parent = try? read(session: parentSession, file: nil)
            }
            transcript = try TranscriptUsageParser.annotate(transcript, source: session.sourceID, parent: parent)
            if session.sourceID == "claude" { transcript.claudeSessionID = ClaudeTelemetrySanitizer.session(session.rawID) }
            transcript = try TranscriptTimingParser.annotate(transcript, source: session.sourceID)
            transcript = TranscriptToolDiagnostics.annotate(transcript)
            return transcript
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func roots(for source: String) -> [URL] {
        guard let config = TranscriptSource.all[source] else { return [] }
        if let value = environment[config.variable], !value.isEmpty {
            return value.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        }
        if source == "nessy", let fallback = environment["NESSY_HOME"], !fallback.isEmpty {
            return fallback.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        }
        if ["opencode", "amp", "kilo"].contains(source), let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return [URL(fileURLWithPath: xdg).appendingPathComponent(source)]
        }
        return config.paths.map { home.appendingPathComponent($0) }
    }

    private func read(session: UsageSession, file: URL?) throws -> SessionTranscript {
        if let file { return try readFiles([file], source: session.sourceID, sessionID: session.rawID, imported: true) }
        let roots = roots(for: session.sourceID)
        guard !roots.isEmpty else {
            throw TranscriptError.unavailable(L10n.text("Для \(session.sourceLabel) пока нет автоматического поиска истории. Можно открыть сохранённый чат в JSON или JSONL."))
        }
        var matched: [URL] = []
        var unmatched: [URL] = []
        var databases: [URL] = []
        var inspected = 0
        var discoveryIncomplete = false
        var databaseFailure: String?
        let fm = FileManager.default
        let skipped = Set(["node_modules", ".git", "plugins", "skills", "cache", "debug", "file-history", "backups", "memories", "memory", "scratch", "browser_sandbox", "history", "usage"])
        let antigravitySkipped = Set(["steps", "tasks", "chunks", "media", ".user_uploaded"])
        for root in roots where fm.fileExists(atPath: root.path) {
            let scanRoots: [URL]
            switch session.sourceID {
            case "codex": scanRoots = [root.appendingPathComponent("sessions"), root.appendingPathComponent("archived_sessions")]
            case "claude": scanRoots = [root.appendingPathComponent("projects")]
            case "nessy":
                let projects = root.appendingPathComponent("projects")
                scanRoots = fm.fileExists(atPath: projects.path) ? [projects] : [root]
            case "gemini": scanRoots = [root]
            case "amp": scanRoots = [root.appendingPathComponent("threads")]
            case "copilot": scanRoots = [root.appendingPathComponent("session-state")]
            default: scanRoots = [root]
            }
            for scanRoot in scanRoots {
                guard let enumerator = fm.enumerator(at: scanRoot, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                    options: [], errorHandler: { _, _ in discoveryIncomplete = true; return true }) else { continue }
                for case let url as URL in enumerator {
                    try Task.checkCancellation()
                    let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                    if info.isDirectory == true {
                        if skipped.contains(url.lastPathComponent)
                            || (session.sourceID == "antigravity" && antigravitySkipped.contains(url.lastPathComponent)) {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    guard info.isRegularFile == true else { continue }
                    inspected += 1
                    guard inspected <= 30_000 else { discoveryIncomplete = true; break }
                    if ["db", "sqlite", "sqlite3"].contains(url.pathExtension) {
                        databases.append(url); continue
                    }
                    guard ["json", "jsonl", "ndjson"].contains(url.pathExtension),
                          !url.lastPathComponent.hasSuffix(".settings.json"),
                          !url.lastPathComponent.hasSuffix(".runtime.json"),
                          !["settings.json", "config.json", "auth.json", "history.jsonl", "sessions-index.json"].contains(url.lastPathComponent) else { continue }
                    if Self.matches(url: url, sessionID: session.rawID) { matched.append(url) }
                    else { unmatched.append(url) }
                }
            }
        }
        for url in unmatched {
            try Task.checkCancellation()
            if !matched.isEmpty, Self.hasDistinctForeignUUID(url: url, source: session.sourceID, sessionID: session.rawID) {
                continue
            }
            do { if try headerMatches(url, sessionID: session.rawID) { matched.append(url) } }
            catch is CancellationError { throw CancellationError() }
            catch { discoveryIncomplete = true }
        }
        // Databases contain many sessions. Every query below is bound to the selected ID.
        for database in databases.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            if session.sourceID == "antigravity" && !Self.matches(url: database, sessionID: session.rawID) { continue }
            let records: [[String: Any]]
            do { records = try TranscriptDatabase.read(database, sessionID: session.rawID) }
            catch is CancellationError { throw CancellationError() }
            catch { databaseFailure = error.localizedDescription; continue }
            if !records.isEmpty {
                var decoder = TranscriptDecoder(source: session.sourceID)
                for record in records { decoder.append(record) }
                let events = decoder.finish()
                var notices: [String] = []
                if !events.contains(where: \.isMessage) { notices.append(L10n.text("В базе найдены только служебные записи. Текст переписки в этом формате недоступен.")) }
                return .init(events: events, files: [database], notices: notices)
            }
        }
        guard !matched.isEmpty else {
            if let databaseFailure { throw TranscriptError.unreadable(databaseFailure) }
            let message = session.sourceID == "antigravity" && !databases.isEmpty
                ? L10n.text("Antigravity хранит эту историю в бинарном формате. Текст чата из него пока не читается. Можно открыть JSON-экспорт сессии.")
                : L10n.text("Не удалось найти сохранённую переписку этой сессии. История могла быть удалена, отключена или сохранена в другой папке. Выберите файл чата вручную.")
            throw TranscriptError.unavailable(discoveryIncomplete ? message + L10n.text(" Часть папок недоступна для чтения.") : message)
        }
        matched.sort { $0.path < $1.path }
        // Legacy OpenCode stores one JSON document per message, with separate parts.
        if session.sourceID == "opencode", let first = matched.first,
           first.path.contains("/storage/message/") {
            var records: [[String: Any]] = []
            var bytes = 0
            var invalid = 0
            func readPart(_ url: URL) throws -> [[String: Any]] {
                try Task.checkCancellation()
                let parsed = try Self.records(at: url, byteLimit: byteLimit - bytes)
                bytes += parsed.bytes
                invalid += parsed.invalid
                return parsed.records
            }
            let messageFiles = matched.filter { $0.path.contains("/storage/message/") }
            for url in messageFiles {
                var message = try readPart(url).first ?? [:]
                let partsRoot = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("part").appendingPathComponent(url.deletingPathExtension().lastPathComponent)
                let parts = (try? fm.contentsOfDirectory(at: partsRoot, includingPropertiesForKeys: nil)) ?? []
                message["parts"] = try parts.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
                    .flatMap { try readPart($0) }
                records.append(message)
            }
            var decoder = TranscriptDecoder(source: session.sourceID)
            for record in records { try Task.checkCancellation(); decoder.append(record) }
            let notices = invalid > 0 ? [L10n.text("Не удалось разобрать строк: \(invalid). Они сохранены в служебных событиях; история может быть неполной.")] : []
            return .init(events: decoder.finish(), files: messageFiles, notices: notices, usageUncertain: invalid > 0)
        }
        // A sidecar and a wire log may describe the same session. Prefer the complete
        // conversation, never concatenate backups into a misleading mixed timeline.
        let preferred = matched.sorted { lhs, rhs in
            func score(_ url: URL) -> Int {
                if url.lastPathComponent == "context.jsonl" || url.lastPathComponent == "transcript_full.jsonl" { return 0 }
                if session.sourceID == "nessy" && url.deletingLastPathComponent().lastPathComponent == "chats" { return 0 }
                if url.lastPathComponent == "wire.jsonl" || url.lastPathComponent == "transcript.jsonl" { return 2 }
                if url.path.contains("archived_sessions") { return 3 }
                return 1
            }
            return score(lhs) == score(rhs) ? lhs.path < rhs.path : score(lhs) < score(rhs)
        }
        let subagents = session.sourceID == "claude" ? preferred.filter { $0.path.contains("/\(session.rawID)/subagents/") } : []
        let main = preferred.first { !subagents.contains($0) } ?? preferred[0]
        var transcript = try readFiles([main] + subagents.filter { $0 != main }, source: session.sourceID, sessionID: session.rawID)
        if session.sourceID == "antigravity" {
            let matchingDatabases = databases.filter { Self.matches(url: $0, sessionID: session.rawID) }
                .sorted { $0.path < $1.path }
            for database in matchingDatabases {
                if let stepMetrics = try? TranscriptDatabase.readAntigravityStepMetrics(database), !stepMetrics.isEmpty {
                    Self.applyAntigravityStepMetrics(stepMetrics, to: &transcript)
                    break
                }
            }
        }
        if preferred.count > 1 {
            transcript.relatedFiles = preferred.filter { $0 != main }
            transcript.notices.append(L10n.text("Есть дополнительные журналы этой сессии. Они доступны в меню «Другие журналы»."))
        }
        if discoveryIncomplete { transcript.notices.append(L10n.text("Некоторые папки не удалось проверить. Можно выбрать файл вручную.")) }
        return transcript
    }

    static func matches(url: URL, sessionID: String) -> Bool {
        guard !sessionID.isEmpty else { return false }
        let id = sessionID.hasSuffix(".jsonl") ? String(sessionID.dropLast(6)) : sessionID
        let stem = url.deletingPathExtension().lastPathComponent
        let leaf = (id as NSString).lastPathComponent
        if url.lastPathComponent == "chat-messages.json", id.split(separator: "/").count == 3 {
            let chat = url.deletingLastPathComponent()
            let project = chat.deletingLastPathComponent().deletingLastPathComponent()
            let channel = project.deletingLastPathComponent().deletingLastPathComponent()
            return [channel.lastPathComponent, project.lastPathComponent, chat.lastPathComponent].joined(separator: "/") == id
        }
        if stem == id || stem == leaf || stem.hasSuffix("_" + leaf) { return true }
        if leaf.count >= 36, UUID(uuidString: String(leaf.suffix(36))) != nil,
           stem.hasSuffix(String(leaf.suffix(36))) { return true }
        if url.deletingLastPathComponent().lastPathComponent == leaf { return true }
        if !leaf.isEmpty, ["transcript_full.jsonl", "transcript.jsonl"].contains(url.lastPathComponent),
           url.path.contains("/" + leaf + "/.system_generated/logs/") { return true }
        if !leaf.isEmpty, url.path.contains("/" + leaf + "/subagents/") { return true }
        if id.contains("/"), url.path.contains("/" + id + "/") { return true }
        return false
    }

    private static func hasDistinctForeignUUID(url: URL, source: String, sessionID: String) -> Bool {
        let id = sessionID.hasSuffix(".jsonl") ? String(sessionID.dropLast(6)) : sessionID
        let leaf = (id as NSString).lastPathComponent
        let targetUUID = leaf.count >= 36 ? UUID(uuidString: String(leaf.suffix(36))) : nil
        guard let targetUUID else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        if source == "claude" || source == "nessy" {
            if let fileUUID = UUID(uuidString: stem) { return fileUUID != targetUUID }
            let parent = url.deletingLastPathComponent()
            if let ownerUUID = UUID(uuidString: parent.lastPathComponent) {
                return ownerUUID != targetUUID
            }
            if parent.lastPathComponent == "subagents",
               let ownerUUID = UUID(uuidString: parent.deletingLastPathComponent().lastPathComponent) {
                return ownerUUID != targetUUID
            }
            return false
        }
        if source == "codex", stem.count >= 36, let rolloutUUID = UUID(uuidString: String(stem.suffix(36))) {
            return rolloutUUID != targetUUID
        }
        if source == "antigravity" {
            let logs = url.deletingLastPathComponent()
            if logs.lastPathComponent == "logs",
               logs.deletingLastPathComponent().lastPathComponent == ".system_generated",
               let ownerUUID = UUID(uuidString: logs.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) {
                return ownerUUID != targetUUID
            }
        }
        return false
    }

    private static let unicodeEscapeNeedle = Data("\\u".utf8)

    private func headerMatches(_ url: URL, sessionID: String) throws -> Bool {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        if size > byteLimit || size == 0 { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: url.pathExtension == "json" ? size : 128 * 1024) ?? Data()
        let fastNeedle: Data? = (!sessionID.isEmpty && !sessionID.contains("\\") && !sessionID.contains("\""))
            ? Data(sessionID.utf8) : nil
        // Inspect only identities, not arbitrary occurrences of an ID in chat text.
        let candidates: [Data] = ["jsonl", "ndjson"].contains(url.pathExtension)
            ? data.split(separator: UInt8(10)).prefix(3).map { Data($0) } : [data]
        for candidate in candidates {
            if let fastNeedle, candidate.range(of: fastNeedle) == nil,
               candidate.range(of: Self.unicodeEscapeNeedle) == nil {
                continue
            }
            guard let record = (try? JSONSerialization.jsonObject(with: candidate)) as? [String: Any] else { continue }
            let payload = TranscriptJSON.object(record["payload"])
            for key in ["sessionId", "sessionID", "session_id", "id"] where record[key] as? String == sessionID || payload[key] as? String == sessionID { return true }
        }
        return false
    }

    private func readFiles(_ files: [URL], source: String, sessionID: String, imported: Bool = false) throws -> SessionTranscript {
        var decoder = TranscriptDecoder(source: source)
        var notices: [String] = imported ? [L10n.text("Открыт выбранный файл. Его содержимое может отличаться от сессии в статистике.")] : []
        var uncertain = false
        var totalBytes = 0
        for (index, url) in files.enumerated() {
            try Task.checkCancellation()
            // Identity uses the full path; the UI displays just the filename.
            decoder.origin = index == 0 ? nil : url.path
            let parsed = try Self.records(at: url, byteLimit: byteLimit - totalBytes)
            totalBytes += parsed.bytes
            uncertain = uncertain || parsed.invalid > 0
            if parsed.invalid > 0 { notices.append(L10n.text("Не удалось разобрать строк: \(parsed.invalid). Они сохранены в служебных событиях; история может быть неполной.")) }
            for record in parsed.records { try Task.checkCancellation(); decoder.append(record) }
        }
        let events = decoder.finish()
        guard !events.isEmpty else { throw TranscriptError.unavailable(L10n.text("Файл пока не содержит записей. Обновите историю после следующего сообщения.")) }
        if !events.contains(where: { $0.isMessage || $0.kind == .thinking }) {
            notices.append(L10n.text("В журнале нет распознанных сообщений. Все доступные записи находятся в служебных событиях."))
        }
        return .init(events: events, files: files, notices: notices, usageUncertain: uncertain)
    }

    private static func applyAntigravityStepMetrics(_ metricsByStep: [Int64: AntigravityStepMetrics], to transcript: inout SessionTranscript) {
        var handledSteps = Set<Int64>()
        for index in transcript.events.indices {
            guard let record = transcript.events[index].records.first?.parsedObject,
                  record["type"] as? String == "PLANNER_RESPONSE",
                  let stepNumber = record["step_index"] as? NSNumber else { continue }
            let step = stepNumber.int64Value
            guard let metrics = metricsByStep[step] else { continue }
            if transcript.events[index].effort == nil,
               let effort = TranscriptEffort.fromModel(metrics.displayModel) ?? TranscriptEffort.fromModel(metrics.model) {
                transcript.events[index].effort = effort
            }
            if transcript.events[index].model == nil, let model = metrics.model, !model.isEmpty {
                transcript.events[index].model = model
            }
            guard transcript.events[index].kind == .assistant || transcript.events[index].kind == .thinking else { continue }
            if transcript.events[index].thinking != nil {
                transcript.events[index].thinking?.applyRecordedUsage(
                    reasoningTokens: metrics.reasoningTokens,
                    outputTokens: metrics.outputTokens
                )
                handledSteps.insert(step)
            } else if let reasoning = metrics.reasoningTokens, reasoning > 0 {
                transcript.events[index].thinking = TranscriptThinking(
                    text: "",
                    isEncrypted: true,
                    tokens: reasoning,
                    tokenSource: .recorded,
                    outputTokens: metrics.outputTokens
                )
                handledSteps.insert(step)
            }
        }
        for index in transcript.events.indices {
            guard transcript.events[index].kind == .tool,
                  let record = transcript.events[index].records.first?.parsedObject,
                  record["type"] as? String == "PLANNER_RESPONSE",
                  let stepNumber = record["step_index"] as? NSNumber else { continue }
            let step = stepNumber.int64Value
            guard !handledSteps.contains(step),
                  let metrics = metricsByStep[step],
                  let reasoning = metrics.reasoningTokens, reasoning > 0 else { continue }
            transcript.events[index].thinking = TranscriptThinking(
                text: "",
                isEncrypted: true,
                tokens: reasoning,
                tokenSource: .recorded,
                outputTokens: metrics.outputTokens
            )
            handledSteps.insert(step)
        }
    }

    static func records(at url: URL, byteLimit: Int = maximumBytes) throws -> (records: [[String: Any]], invalid: Int, bytes: Int) {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= byteLimit else { throw TranscriptError.tooLarge }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= byteLimit else { throw TranscriptError.tooLarge }
        func arrayRecords(_ items: [Any], unwrapExport: Bool = false) throws -> (records: [[String: Any]], invalid: Int) {
            var records: [[String: Any]] = []
            var invalid = 0
            for item in items {
                try Task.checkCancellation()
                if let row = item as? [String: Any] {
                    // OpenCode's export wraps each message in {info, parts}.
                    if unwrapExport, var info = row["info"] as? [String: Any] { info["parts"] = row["parts"]; records.append(info) }
                    else { records.append(row) }
                } else {
                    invalid += 1
                    let raw = try JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed, .sortedKeys])
                    records.append(["type": "unparsed", "original_line": String(decoding: raw, as: UTF8.self)])
                }
            }
            return (records, invalid)
        }
        if !Self.isDefinitelyMultiObjectNDJSON(data),
           let json = autoreleasepool(invoking: { try? JSONSerialization.jsonObject(with: data) }) {
            if let records = json as? [Any] {
                let parsed = try arrayRecords(records)
                return (parsed.records, parsed.invalid, data.count)
            }
            if let record = json as? [String: Any] {
                for key in ["messages", "chatMessages", "events"] {
                    if let records = record[key] as? [Any] {
                        var metadata = record
                        metadata.removeValue(forKey: key)
                        metadata["type"] = "session_metadata"
                        let parsed = try arrayRecords(records, unwrapExport: true)
                        return ([metadata] + parsed.records, parsed.invalid, data.count)
                    }
                }
                return ([record], 0, data.count)
            }
        }
        var records: [[String: Any]] = []
        var invalid = 0
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            try Task.checkCancellation()
            let lineEnd = data[lineStart...].firstIndex(of: 10) ?? data.endIndex
            let line = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? lineEnd + 1 : data.endIndex
            if line.allSatisfy({ $0 == 32 || $0 == 13 || $0 == 9 }) { continue }
            let parsedRow: [String: Any]? = autoreleasepool {
                (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            }
            if let record = parsedRow { records.append(record) }
            else {
                invalid += 1
                records.append(["type": "unparsed", "original_line": String(decoding: line, as: UTF8.self)])
            }
        }
        return (records, invalid, data.count)
    }

    /// Detects `{"..."}\n{"...` in O(1) at the first line break. In RFC 8259 JSON,
    /// raw 0x0A is never valid inside a string literal and `}` followed by `{`
    /// without `,` is never valid in a single JSON document.
    private static func isDefinitelyMultiObjectNDJSON(_ data: Data) -> Bool {
        func isWS(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 13 || b == 10 }
        guard let firstBrace = data.firstIndex(where: { !isWS($0) }), data[firstBrace] == 123,
              let newline = data[firstBrace...].firstIndex(of: 10), newline > firstBrace else {
            return false
        }
        var before = newline - 1
        while before > firstBrace && isWS(data[before]) { before -= 1 }
        guard data[before] == 125 else { return false }
        let afterStart = newline + 1
        guard afterStart < data.endIndex,
              let nextToken = data[afterStart...].firstIndex(where: { !isWS($0) }) else {
            return false
        }
        return data[nextToken] == 123
    }
}

struct AntigravityStepMetrics: Sendable {
    var model: String?
    var displayModel: String?
    var outputTokens: Int64?
    var reasoningTokens: Int64?
}

/// SQLite is supplied by macOS. Read-only connections and bound session IDs keep
/// an active agent's database intact, including its WAL. No CLI or network needed.
enum TranscriptDatabase {
    static func readAntigravityStepMetrics(_ url: URL) throws -> [Int64: AntigravityStepMetrics] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        let columns = (try? query(db, "PRAGMA table_info(\"steps\")", values: []).compactMap { $0["name"] as? String }) ?? []
        guard columns.contains("idx"), columns.contains("metadata") else { return [:] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM \"steps\" WHERE metadata IS NOT NULL", -1, &statement, nil) == SQLITE_OK else {
            return [:]
        }
        defer { sqlite3_finalize(statement) }
        var result: [Int64: AntigravityStepMetrics] = [:]
        var totalBytes = 0
        while sqlite3_step(statement) == SQLITE_ROW {
            try Task.checkCancellation()
            let idx = sqlite3_column_int64(statement, 0)
            let count = Int(sqlite3_column_bytes(statement, 1))
            guard count > 0, let pointer = sqlite3_column_blob(statement, 1) else { continue }
            totalBytes += count
            guard totalBytes <= TranscriptService.maximumBytes else { break }
            let buffer = UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: UInt8.self), count: count)
            if let parsed = parseAntigravityMetadata(buffer) {
                result[idx] = parsed
            }
        }
        return result
    }

    private static func parseAntigravityMetadata(_ bytes: UnsafeBufferPointer<UInt8>) -> AntigravityStepMetrics? {
        func readVarint(_ index: inout Int, end: Int) -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < end, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return value }
                shift += 7
            }
            return nil
        }

        var metrics = AntigravityStepMetrics()
        var topIndex = 0
        let topEnd = bytes.count
        var modelUsageRange: Range<Int>?

        while topIndex < topEnd {
            guard let tag = readVarint(&topIndex, end: topEnd) else { break }
            let field = tag >> 3
            let wire = tag & 0x07
            switch wire {
            case 0:
                guard readVarint(&topIndex, end: topEnd) != nil else { return nil }
            case 1:
                guard topIndex + 8 <= topEnd else { return nil }
                topIndex += 8
            case 2:
                guard let lenU64 = readVarint(&topIndex, end: topEnd),
                      let len = Int(exactly: lenU64),
                      len >= 0, topIndex + len <= topEnd else { return nil }
                let range = topIndex..<(topIndex + len)
                topIndex += len
                if field == 9 {
                    modelUsageRange = range
                } else if field == 21 {
                    let text = String(decoding: bytes[range], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { metrics.displayModel = text }
                }
            case 5:
                guard topIndex + 4 <= topEnd else { return nil }
                topIndex += 4
            default:
                return nil
            }
        }

        if let usageRange = modelUsageRange {
            var idx = usageRange.lowerBound
            let end = usageRange.upperBound
            while idx < end {
                guard let tag = readVarint(&idx, end: end) else { break }
                let field = tag >> 3
                let wire = tag & 0x07
                switch wire {
                case 0:
                    guard let val = readVarint(&idx, end: end) else { break }
                    if field == 3, let out = Int64(exactly: val) { metrics.outputTokens = out }
                    else if field == 9, let reason = Int64(exactly: val) { metrics.reasoningTokens = reason }
                case 1:
                    guard idx + 8 <= end else { idx = end; break }
                    idx += 8
                case 2:
                    guard let lenU64 = readVarint(&idx, end: end),
                          let len = Int(exactly: lenU64),
                          len >= 0, idx + len <= end else { idx = end; break }
                    if field == 1 {
                        let text = String(decoding: bytes[idx..<(idx + len)], as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty, !text.lowercased().hasPrefix("model_placeholder") {
                            metrics.model = text
                        }
                    }
                    idx += len
                case 5:
                    guard idx + 4 <= end else { idx = end; break }
                    idx += 4
                default:
                    idx = end
                }
            }
        }

        guard metrics.reasoningTokens != nil || metrics.outputTokens != nil || metrics.displayModel != nil || metrics.model != nil else {
            return nil
        }
        return metrics
    }

    static func read(_ url: URL, sessionID: String) throws -> [[String: Any]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw TranscriptError.unreadable(L10n.text("Не удалось открыть базу истории: \(url.lastPathComponent)."))
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)
        try query(db, "BEGIN", values: []).forEach { _ in }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        let tables = try query(db, "SELECT name FROM sqlite_master WHERE type = 'table'", values: []).compactMap { $0["name"] as? String }
        for table in ["transcript_events", "session_message", "message", "messages", "model_usage"] where tables.contains(table) {
            let columns = try query(db, "PRAGMA table_info(\"\(table)\")", values: []).compactMap { $0["name"] as? String }
            guard let sessionColumn = ["session_id", "sessionId", "sessionID"].first(where: columns.contains) else { continue }
            let order = ["seq", "sequence", "time_created", "created_at", "timestamp", "id"].first(where: columns.contains)
            let sql = "SELECT * FROM \"\(table)\" WHERE \"\(sessionColumn)\" = ?" + (order.map { " ORDER BY \"\($0)\"" } ?? "")
            let rows = try query(db, sql, values: [sessionID])
            guard !rows.isEmpty else { continue }
            var partsByMessage: [String: [[String: Any]]] = [:]
            for partsTable in ["part", "session_part"] where tables.contains(partsTable) {
                let partColumns = try query(db, "PRAGMA table_info(\"\(partsTable)\")", values: []).compactMap { $0["name"] as? String }
                guard partColumns.contains("session_id"), partColumns.contains("message_id") else { continue }
                let partOrder = partColumns.contains("id") ? " ORDER BY id" : ""
                for part in try query(db, "SELECT * FROM \"\(partsTable)\" WHERE session_id = ?" + partOrder, values: [sessionID]) {
                    guard let id = part["message_id"] as? String else { continue }
                    partsByMessage[id, default: []].append(unpack(part))
                }
            }
            return rows.map { row in
                var record = unpack(row)
                if let id = row["id"] as? String, let parts = partsByMessage[id] { record["parts"] = parts }
                // Goose stores content as a JSON string; Hermes uses text plus a
                // serialized tool_calls column. Decode either without losing fields.
                for key in ["content", "tool_calls"] {
                    if let text = record[key] as? String, let data = text.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) { record[key] = json }
                }
                return record
            }
        }
        return []
    }

    private static func unpack(_ row: [String: Any]) -> [String: Any] {
        for key in ["event_json", "data", "message_json"] {
            if let text = row[key] as? String, let data = text.data(using: .utf8),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                var result = row
                result.removeValue(forKey: key)
                result.merge(json) { _, new in new }
                return result
            }
        }
        return row
    }

    private static func query(_ db: OpaquePointer?, _ sql: String, values: [String]) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw TranscriptError.unreadable(L10n.text("Формат базы истории не удалось прочитать.")) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            guard let count = Int32(exactly: value.utf8.count) else { throw TranscriptError.tooLarge }
            let status = value.withCString {
                sqlite3_bind_text(statement, Int32(index + 1), $0, count, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard status == SQLITE_OK else { throw TranscriptError.unreadable(L10n.text("Формат базы истории не удалось прочитать.")) }
        }
        var rows: [[String: Any]] = []
        var bytes = 0
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw TranscriptError.unreadable(L10n.text("База истории занята или повреждена. Попробуйте обновить чат.")) }
            var row: [String: Any] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                let count = Int(sqlite3_column_bytes(statement, index))
                bytes += count
                guard bytes <= TranscriptService.maximumBytes else { throw TranscriptError.tooLarge }
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(statement, index)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, index)
                case SQLITE_TEXT:
                    row[name] = String(decoding: UnsafeBufferPointer(start: sqlite3_column_text(statement, index), count: count), as: UTF8.self)
                case SQLITE_BLOB: row[name] = "[Бинарные данные: \(count) байт]"
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }
}
