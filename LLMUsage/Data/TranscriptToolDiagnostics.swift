import Foundation

struct TranscriptToolIssue: Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Equatable, Sendable {
        case contextBloat
        case redundantDuplicate
        case environmentMismatch
        case missingTarget
        case emptyProbe
        case explicitError

        var id: String { rawValue }

        var title: String {
            switch self {
            case .contextBloat: return L10n.text("Переполнение контекста")
            case .redundantDuplicate: return L10n.text("Повторный вызов")
            case .environmentMismatch: return L10n.text("Среда / утилита")
            case .missingTarget: return L10n.text("Путь / 404")
            case .emptyProbe: return L10n.text("Холостой поиск")
            case .explicitError: return L10n.text("Ошибка вызова")
            }
        }

        var shortBadgeTitle: String {
            switch self {
            case .contextBloat: return L10n.text("Переполнение")
            case .redundantDuplicate: return L10n.text("Повтор")
            case .environmentMismatch: return L10n.text("Среда")
            case .missingTarget: return L10n.text("Путь / 404")
            case .emptyProbe: return L10n.text("Пустой поиск")
            case .explicitError: return L10n.text("Ошибка")
            }
        }

        var symbol: String {
            switch self {
            case .contextBloat: return "arrow.up.left.and.arrow.down.right.circle"
            case .redundantDuplicate: return "repeat"
            case .environmentMismatch: return "wrench.and.screwdriver"
            case .missingTarget: return "questionmark.folder"
            case .emptyProbe: return "magnifyingglass"
            case .explicitError: return "exclamationmark.circle"
            }
        }
    }

    enum ReasonCode: String, Equatable, Sendable {
        case runtimeTruncated
        case largeContextDump
        case duplicateRead
        case duplicateQuery
        case missingCommand
        case missingModule
        case emptyToolSearch
        case httpError
        case missingFileOrPath
        case softToolError
        case noSearchMatches
        case emptySearchOutput
        case executionFailed
    }

    var kind: Kind
    var reasonCode: ReasonCode
    var detail: String?
    var duplicateCallNumber: Int?
    var duplicateEventID: String?
    var estimatedContextTokens: Int64

    var reason: String {
        switch reasonCode {
        case .runtimeTruncated:
            if let detail, !detail.isEmpty {
                return L10n.text("Вывод превысил лимит и был обрезан (\(detail))")
            }
            return L10n.text("Вывод инструмента превысил лимит и был обрезан рантаймом")
        case .largeContextDump:
            if let detail, !detail.isEmpty {
                return L10n.text("Крупный сырой вывод в контекст (\(detail))")
            }
            return L10n.text("Крупный нефильтрованный вывод напрямую в контекст сессии")
        case .duplicateRead:
            if let n = duplicateCallNumber {
                return L10n.text("Повторяет чтение файла из вызова #\(n) без промежуточных правок")
            }
            return L10n.text("Повторное чтение того же файла без промежуточных правок")
        case .duplicateQuery:
            if let n = duplicateCallNumber {
                return L10n.text("Повторяет идентичный запрос из вызова #\(n) без изменений")
            }
            return L10n.text("Повторный идентичный запрос без изменений в проекте")
        case .missingCommand:
            if let detail, !detail.isEmpty {
                return L10n.text("Утилита «\(detail)» отсутствует в окружении")
            }
            return L10n.text("Вызванная утилита отсутствует в окружении")
        case .missingModule:
            if let detail, !detail.isEmpty {
                return L10n.text("Модуль или пакет «\(detail)» не установлен в окружении")
            }
            return L10n.text("Требуемый модуль не установлен в окружении")
        case .emptyToolSearch:
            return L10n.text("Запрошенные инструменты не найдены в текущем окружении")
        case .httpError:
            if let detail, !detail.isEmpty {
                return L10n.text("Ресурс недоступен (\(detail)) — тело ответа не получено")
            }
            return L10n.text("Удалённый ресурс вернул ошибку — тело ответа не получено")
        case .missingFileOrPath:
            if let detail, !detail.isEmpty {
                return L10n.text("Файл или путь не найден: \(detail)")
            }
            return L10n.text("Обращение к несуществующему файлу или каталогу")
        case .softToolError:
            if let detail, !detail.isEmpty {
                return L10n.text("Инструмент вернул сообщение об ошибке: \(detail)")
            }
            return L10n.text("Инструмент вернул ошибку без кода сбоя")
        case .noSearchMatches:
            return L10n.text("Поиск не нашёл совпадений (0 результатов)")
        case .emptySearchOutput:
            return L10n.text("Поисковая команда завершилась с пустым ответом")
        case .executionFailed:
            if let detail, !detail.isEmpty {
                return L10n.text("Вызов завершился с ошибкой: \(detail)")
            }
            return L10n.text("Вызов инструмента завершился с ошибкой")
        }
    }

    var searchableText: String {
        [kind.title, kind.shortBadgeTitle, reason, detail ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

struct TranscriptFlaggedToolCall: Identifiable, Sendable {
    var id: String
    var callNumber: Int
    var toolName: String
    var summary: String?
    var timestamp: Date?
    var model: String?
    var effort: String?
    var origin: String?
    var issue: TranscriptToolIssue
    var requestIDs: [String]
    var turnUsage: TokenUsage
    var isPureWasteTurn: Bool
}

struct TranscriptToolWasteCategorySummary: Identifiable, Sendable {
    var kind: TranscriptToolIssue.Kind
    var id: String { kind.id }
    var count: Int
    var estimatedContextTokens: Int64
}

struct TranscriptToolWasteSummary: Sendable {
    var totalToolCalls: Int = 0
    var flaggedCalls: [TranscriptFlaggedToolCall] = []
    var categories: [TranscriptToolWasteCategorySummary] = []
    var pureWasteRequestCount: Int = 0
    var pureWasteUsage: TokenUsage = .zero
    var mixedAffectedRequestCount: Int = 0
    var mixedAffectedUsage: TokenUsage = .zero
    var estimatedContextBloatTokens: Int64 = 0

    var flaggedCount: Int { flaggedCalls.count }
    var softIssueCount: Int { flaggedCalls.filter { $0.issue.kind != .explicitError }.count }

    var issueShare: Double? {
        guard totalToolCalls > 0 else { return nil }
        return Double(flaggedCalls.count) / Double(totalToolCalls)
    }
}

/// Static, zero-LLM sequence analyzer for tool calls. Keeps `event.isError`
/// strictly for recorded execution failures while surfacing wasted turns,
/// environment mismatches, blind probes, duplicate reads and context bloat.
enum TranscriptToolDiagnostics {
    static let largeOutputByteThreshold = 32 * 1024

    private struct SeenRead {
        var callNumber: Int
        var eventID: String
        var path: String
    }

    private struct SeenCall {
        var callNumber: Int
        var eventID: String
    }

    static func annotate(_ original: SessionTranscript) -> SessionTranscript {
        var transcript = original
        var seenFileReads: [String: SeenRead] = [:]
        var seenSearches: [String: SeenCall] = [:]
        var seenWebFetches: [String: SeenCall] = [:]
        var seenMCPReads: [String: [String: SeenCall]] = [:]
        var callOrdinal = 0

        for index in transcript.events.indices {
            guard transcript.events[index].kind == .tool,
                  !transcript.events[index].isToolResultOnly else {
                transcript.events[index].toolIssue = nil
                continue
            }
            callOrdinal += 1
            let event = transcript.events[index]
            let fields = parseInputObject(event.input)
            let resolved = resolveToolIdentity(title: event.title, fields: fields)
            let contextTokens = estimateContextTokens(input: event.input, output: event.output)

            // 1. Explicit execution failure
            if event.isError {
                if resolved.isFileMutating || resolved.isShell {
                    seenFileReads.removeAll()
                    seenSearches.removeAll()
                } else if let server = resolved.mcpServer, !resolved.isIdempotentMCPRead {
                    seenMCPReads.removeValue(forKey: server)
                }
                transcript.events[index].toolIssue = TranscriptToolIssue(
                    kind: .explicitError,
                    reasonCode: .executionFailed,
                    detail: firstMeaningfulErrorLine(in: event.output),
                    estimatedContextTokens: contextTokens
                )
                continue
            }

            // State invalidation for mutating calls before checking anything else
            if resolved.isFileMutating {
                if let mutatedPath = extractTargetPath(from: fields), !mutatedPath.isEmpty {
                    let norm = normalizePath(mutatedPath)
                    let base = (norm as NSString).lastPathComponent
                    seenFileReads = seenFileReads.filter { _, entry in
                        entry.path != norm && (entry.path as NSString).lastPathComponent != base
                    }
                } else {
                    seenFileReads.removeAll()
                }
                seenSearches.removeAll()
            } else if let server = resolved.mcpServer, !resolved.isIdempotentMCPRead {
                seenMCPReads.removeValue(forKey: server)
            } else if resolved.isShell {
                let cmd = extractShellCommand(from: fields, rawInput: event.input)
                if !isStrictlyReadOnlyShellCommand(cmd) {
                    seenFileReads.removeAll()
                    seenSearches.removeAll()
                }
            }

            // 2. Context bloat / runtime output overflow
            if event.hasResult, let bloat = detectContextBloat(output: event.output, contextTokens: contextTokens) {
                transcript.events[index].toolIssue = bloat
                continue
            }

            // 3. Environment mismatch / missing CLI utility or module (only shell & ToolSearch)
            if event.hasResult, let envIssue = detectEnvironmentMismatch(
                resolved: resolved,
                fields: fields,
                rawInput: event.input,
                output: event.output,
                contextTokens: contextTokens
            ) {
                transcript.events[index].toolIssue = envIssue
                continue
            }

            // 4. Missing target / HTTP 404 / soft file-or-MCP error
            if event.hasResult, let targetIssue = detectMissingTarget(
                resolved: resolved,
                fields: fields,
                rawInput: event.input,
                output: event.output,
                contextTokens: contextTokens
            ) {
                transcript.events[index].toolIssue = targetIssue
                continue
            }

            // 5. Empty search / blind probe
            if event.hasResult, let probeIssue = detectEmptyProbe(
                resolved: resolved,
                fields: fields,
                rawInput: event.input,
                output: event.output,
                contextTokens: contextTokens
            ) {
                transcript.events[index].toolIssue = probeIssue
                continue
            }

            // 6. Redundant duplicate read/query without intervening mutation
            let signature = canonicalSignature(tool: resolved.canonicalName, fields: fields, rawInput: event.input)
            if !signature.isEmpty {
                if resolved.isFileRead {
                    if let previous = seenFileReads[signature] {
                        transcript.events[index].toolIssue = TranscriptToolIssue(
                            kind: .redundantDuplicate,
                            reasonCode: .duplicateRead,
                            detail: extractTargetPath(from: fields).map { ($0 as NSString).lastPathComponent },
                            duplicateCallNumber: previous.callNumber,
                            duplicateEventID: previous.eventID,
                            estimatedContextTokens: contextTokens
                        )
                        continue
                    } else if event.hasResult {
                        let path = normalizePath(extractTargetPath(from: fields) ?? "")
                        seenFileReads[signature] = SeenRead(callNumber: callOrdinal, eventID: event.id, path: path)
                    }
                } else if resolved.isSearch {
                    if let previous = seenSearches[signature] {
                        transcript.events[index].toolIssue = TranscriptToolIssue(
                            kind: .redundantDuplicate,
                            reasonCode: .duplicateQuery,
                            duplicateCallNumber: previous.callNumber,
                            duplicateEventID: previous.eventID,
                            estimatedContextTokens: contextTokens
                        )
                        continue
                    } else if event.hasResult {
                        seenSearches[signature] = SeenCall(callNumber: callOrdinal, eventID: event.id)
                    }
                } else if resolved.isWebFetch {
                    if let previous = seenWebFetches[signature] {
                        transcript.events[index].toolIssue = TranscriptToolIssue(
                            kind: .redundantDuplicate,
                            reasonCode: .duplicateQuery,
                            duplicateCallNumber: previous.callNumber,
                            duplicateEventID: previous.eventID,
                            estimatedContextTokens: contextTokens
                        )
                        continue
                    } else if event.hasResult {
                        seenWebFetches[signature] = SeenCall(callNumber: callOrdinal, eventID: event.id)
                    }
                } else if resolved.isIdempotentMCPRead, let server = resolved.mcpServer {
                    if let previous = seenMCPReads[server]?[signature] {
                        transcript.events[index].toolIssue = TranscriptToolIssue(
                            kind: .redundantDuplicate,
                            reasonCode: .duplicateQuery,
                            duplicateCallNumber: previous.callNumber,
                            duplicateEventID: previous.eventID,
                            estimatedContextTokens: contextTokens
                        )
                        continue
                    } else if event.hasResult {
                        seenMCPReads[server, default: [:]][signature] = SeenCall(callNumber: callOrdinal, eventID: event.id)
                    }
                }
            }

            transcript.events[index].toolIssue = nil
        }

        return transcript
    }

    static func summarize(
        transcript: SessionTranscript,
        requests: [TranscriptRequest],
        day: UsageDay?
    ) -> TranscriptToolWasteSummary {
        var result = TranscriptToolWasteSummary()
        let requestsByID = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0) })
        let eventsByID = Dictionary(uniqueKeysWithValues: transcript.events.map { ($0.id, $0) })

        // Precompute which requests in scope are 100% pure-waste turns vs mixed turns.
        var pureWasteRequestIDs = Set<String>()
        var mixedRequestIDs = Set<String>()

        for request in requests where !request.isSupplemental {
            let turnEvents = request.eventIDs.compactMap { eventsByID[$0] }
            let toolEvents = turnEvents.filter { $0.kind == .tool && !$0.isToolResultOnly }
            guard !toolEvents.isEmpty else { continue }
            let flaggedTools = toolEvents.filter { $0.toolIssue != nil }
            guard !flaggedTools.isEmpty else { continue }
            let hasAssistantReply = turnEvents.contains { $0.kind == .assistant && !$0.isUsageOnly && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if flaggedTools.count == toolEvents.count && !hasAssistantReply {
                pureWasteRequestIDs.insert(request.id)
                result.pureWasteRequestCount += 1
                result.pureWasteUsage = result.pureWasteUsage + request.usage
            } else {
                mixedRequestIDs.insert(request.id)
                result.mixedAffectedRequestCount += 1
                result.mixedAffectedUsage = result.mixedAffectedUsage + request.usage
            }
        }

        var seenToolCalls = Set<String>()
        var countsByKind: [TranscriptToolIssue.Kind: (count: Int, tokens: Int64)] = [:]
        var callOrdinal = 0

        for event in transcript.events where event.kind == .tool && !event.isToolResultOnly {
            callOrdinal += 1
            let linked = event.requestIDs.compactMap { requestsByID[$0] }
            if let day, linked.isEmpty, event.timestamp.map({ $0 >= day.date && $0 < day.end }) != true { continue }
            if !event.requestIDs.isEmpty && linked.isEmpty { continue }
            if let callID = event.callID,
               !seenToolCalls.insert(callID + "|" + event.requestIDs.sorted().joined(separator: "|")).inserted {
                continue
            }
            result.totalToolCalls += 1
            guard let issue = event.toolIssue else { continue }
            result.estimatedContextBloatTokens += issue.estimatedContextTokens
            var bucket = countsByKind[issue.kind] ?? (0, 0)
            bucket.count += 1
            bucket.tokens += issue.estimatedContextTokens
            countsByKind[issue.kind] = bucket

            let turnUsage = linked.reduce(TokenUsage.zero) { $0 + $1.usage }
            let isPure = !linked.isEmpty && linked.allSatisfy { pureWasteRequestIDs.contains($0.id) }
            let model = event.model ?? linked.first?.model
            let effort = event.effort ?? linked.first?.effort ?? TranscriptEffort.fromModel(model)

            result.flaggedCalls.append(
                TranscriptFlaggedToolCall(
                    id: event.id,
                    callNumber: callOrdinal,
                    toolName: event.title,
                    summary: event.toolSummary,
                    timestamp: event.timestamp,
                    model: model,
                    effort: effort,
                    origin: event.origin,
                    issue: issue,
                    requestIDs: linked.map(\.id),
                    turnUsage: turnUsage,
                    isPureWasteTurn: isPure
                )
            )
        }

        result.categories = TranscriptToolIssue.Kind.allCases.compactMap { kind in
            guard let bucket = countsByKind[kind], bucket.count > 0 else { return nil }
            return TranscriptToolWasteCategorySummary(
                kind: kind,
                count: bucket.count,
                estimatedContextTokens: bucket.tokens
            )
        }.sorted { lhs, rhs in
            lhs.count == rhs.count ? lhs.estimatedContextTokens > rhs.estimatedContextTokens : lhs.count > rhs.count
        }

        return result
    }

    // MARK: - Tool Classification

    private struct ResolvedTool {
        var canonicalName: String
        var isFileRead = false
        var isFileMutating = false
        var isSearch = false
        var isWebFetch = false
        var isToolSearch = false
        var isShell = false
        var mcpServer: String?
        var isIdempotentMCPRead = false
    }

    private static let volatileMCPLeaves: Set<String> = [
        "get_screenshot", "get_selection", "get_viewport", "get_console_message",
        "list_console_messages", "list_network_requests", "list_pages",
        "take_screenshot", "take_snapshot", "take_heapsnapshot", "ping"
    ]

    private static func resolveToolIdentity(title: String, fields: [String: Any]?) -> ResolvedTool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "call_mcp_tool",
           let server = (fields?["ServerName"] ?? fields?["serverName"] ?? fields?["server"]) as? String,
           let tool = (fields?["ToolName"] ?? fields?["toolName"] ?? fields?["tool"]) as? String {
            let leaf = tool.lowercased()
            return ResolvedTool(
                canonicalName: "mcp__\(server.lowercased())__\(leaf)",
                mcpServer: server.lowercased(),
                isIdempotentMCPRead: isReadOnlyMCPLeaf(leaf)
            )
        }
        if lower.hasPrefix("mcp__") {
            let parts = lower.components(separatedBy: "__")
            if parts.count >= 3 {
                let server = parts[1]
                let leaf = parts.dropFirst(2).joined(separator: "__")
                return ResolvedTool(
                    canonicalName: lower,
                    mcpServer: server,
                    isIdempotentMCPRead: isReadOnlyMCPLeaf(leaf)
                )
            }
        }
        var res = ResolvedTool(canonicalName: lower)
        switch lower {
        case "read", "read_file", "view_file", "cat_file", "open_file":
            res.isFileRead = true
        case "edit", "multiedit", "write", "edit_file", "write_file", "replace_file_content",
             "multi_replace_file_content", "notebookedit", "apply_patch", "create_file",
             "delete_file", "str_replace_editor", "file_change", "filechange":
            res.isFileMutating = true
        case "glob", "grep", "find_by_name", "grep_search", "list_dir", "list_directory",
             "search_files", "file_search", "codebase_search":
            res.isSearch = true
        case "webfetch", "web_fetch", "fetch", "fetch_url", "http_request":
            res.isWebFetch = true
        case "toolsearch", "tool_search":
            res.isToolSearch = true
        case "bash", "exec", "run_command", "shell", "execute_command",
             "command_execution", "terminal", "cmd", "zsh", "sh", "js":
            res.isShell = true
        default:
            break
        }
        return res
    }

    private static func isReadOnlyMCPLeaf(_ leaf: String) -> Bool {
        guard !volatileMCPLeaves.contains(leaf) else { return false }
        for prefix in ["get_", "list_", "read_", "scan_", "search_", "inspect_", "find_"] {
            if leaf.hasPrefix(prefix) { return true }
        }
        return false
    }

    // MARK: - Heuristic Detectors

    private static func detectContextBloat(output: String, contextTokens: Int64) -> TranscriptToolIssue? {
        if output.contains("exceeds maximum allowed tokens") {
            let detail = extractParenthesizedMetric(from: output, marker: "result (")
            return TranscriptToolIssue(
                kind: .contextBloat,
                reasonCode: .runtimeTruncated,
                detail: detail,
                estimatedContextTokens: contextTokens
            )
        }
        if output.contains("<persisted-output>") || output.contains("Output too large (") {
            let detail = extractParenthesizedMetric(from: output, marker: "Output too large (")
            return TranscriptToolIssue(
                kind: .contextBloat,
                reasonCode: .runtimeTruncated,
                detail: detail,
                estimatedContextTokens: contextTokens
            )
        }
        if output.contains("The tool's output was truncated due to being too long")
            || output.contains("Warning: truncated output (") {
            return TranscriptToolIssue(
                kind: .contextBloat,
                reasonCode: .runtimeTruncated,
                detail: nil,
                estimatedContextTokens: contextTokens
            )
        }
        let byteCount = output.utf8.count
        if byteCount >= largeOutputByteThreshold {
            let kb = Int((Double(byteCount) / 1024.0).rounded())
            return TranscriptToolIssue(
                kind: .contextBloat,
                reasonCode: .largeContextDump,
                detail: "\(kb) KB",
                estimatedContextTokens: contextTokens
            )
        }
        return nil
    }

    private static func detectEnvironmentMismatch(
        resolved: ResolvedTool,
        fields: [String: Any]?,
        rawInput: String,
        output: String,
        contextTokens: Int64
    ) -> TranscriptToolIssue? {
        if resolved.isToolSearch {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "No matching tools found" || trimmed == "No tools found" {
                return TranscriptToolIssue(
                    kind: .environmentMismatch,
                    reasonCode: .emptyToolSearch,
                    estimatedContextTokens: contextTokens
                )
            }
            return nil
        }
        guard resolved.isShell else { return nil }
        let command = extractShellCommand(from: fields, rawInput: rawInput)
        // Never inspect output of grep/git-diff/cat searching source code that may mention errors literally.
        if isCodeTextInspectionCommand(command) { return nil }

        for rawLine in output.prefix(8192).components(separatedBy: .newlines).prefix(60) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let missingCmd = extractMissingCommand(from: line) {
                return TranscriptToolIssue(
                    kind: .environmentMismatch,
                    reasonCode: .missingCommand,
                    detail: missingCmd,
                    estimatedContextTokens: contextTokens
                )
            }
            if let missingMod = extractMissingModule(from: line) {
                return TranscriptToolIssue(
                    kind: .environmentMismatch,
                    reasonCode: .missingModule,
                    detail: missingMod,
                    estimatedContextTokens: contextTokens
                )
            }
        }
        return nil
    }

    private static func detectMissingTarget(
        resolved: ResolvedTool,
        fields: [String: Any]?,
        rawInput: String,
        output: String,
        contextTokens: Int64
    ) -> TranscriptToolIssue? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if resolved.isWebFetch {
            for code in ["HTTP 404", "HTTP 403", "HTTP 410", "HTTP 500", "HTTP 502", "HTTP 503", "ENOTFOUND", "ECONNREFUSED"] {
                if trimmed.contains(code) {
                    return TranscriptToolIssue(
                        kind: .missingTarget,
                        reasonCode: .httpError,
                        detail: code,
                        estimatedContextTokens: contextTokens
                    )
                }
            }
            return nil
        }

        if resolved.isFileRead {
            for prefix in ["Error: File does not exist", "File does not exist", "Error: ENOENT", "Path does not exist", "Cannot read file"] {
                if trimmed.hasPrefix(prefix) {
                    return TranscriptToolIssue(
                        kind: .missingTarget,
                        reasonCode: .missingFileOrPath,
                        detail: extractTargetPath(from: fields).map { ($0 as NSString).lastPathComponent },
                        estimatedContextTokens: contextTokens
                    )
                }
            }
            return nil
        }

        if resolved.isShell {
            let command = extractShellCommand(from: fields, rawInput: rawInput)
            if isCodeTextInspectionCommand(command) { return nil }
            for rawLine in trimmed.prefix(4096).components(separatedBy: .newlines).prefix(30) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if let missingPath = extractShellMissingPath(from: line) {
                    return TranscriptToolIssue(
                        kind: .missingTarget,
                        reasonCode: .missingFileOrPath,
                        detail: missingPath,
                        estimatedContextTokens: contextTokens
                    )
                }
            }
            return nil
        }

        if !resolved.isFileMutating && !resolved.isSearch {
            for prefix in ["INTERNAL_ERROR:", "Error: ENOENT", "Error: File does not exist", "Error: Path does not exist", "Invalid input:"] {
                if trimmed.hasPrefix(prefix) {
                    return TranscriptToolIssue(
                        kind: .missingTarget,
                        reasonCode: .softToolError,
                        detail: String(trimmed.prefix(64)),
                        estimatedContextTokens: contextTokens
                    )
                }
            }
        }
        return nil
    }

    private static func detectEmptyProbe(
        resolved: ResolvedTool,
        fields: [String: Any]?,
        rawInput: String,
        output: String,
        contextTokens: Int64
    ) -> TranscriptToolIssue? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)

        if resolved.isSearch {
            if trimmed.isEmpty
                || ["No files found", "No matches found", "No results found", "0 matches", "[]"].contains(trimmed) {
                return TranscriptToolIssue(
                    kind: .emptyProbe,
                    reasonCode: .noSearchMatches,
                    estimatedContextTokens: contextTokens
                )
            }
            return nil
        }

        if resolved.isShell && trimmed.isEmpty {
            let command = extractShellCommand(from: fields, rawInput: rawInput)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isPureShellSearchProbe(command) {
                return TranscriptToolIssue(
                    kind: .emptyProbe,
                    reasonCode: .emptySearchOutput,
                    estimatedContextTokens: contextTokens
                )
            }
        }
        return nil
    }

    // MARK: - String & Input Helpers

    private static func estimateContextTokens(input: String, output: String) -> Int64 {
        let bytes = input.utf8.count + output.utf8.count
        guard bytes > 0 else { return 0 }
        return max(1, Int64((bytes + 3) / 4))
    }

    private static func parseInputObject(_ input: String) -> [String: Any]? {
        guard !input.isEmpty, let data = input.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func extractTargetPath(from fields: [String: Any]?) -> String? {
        guard let fields else { return nil }
        for key in ["file_path", "path", "Path", "TargetFile", "filePath", "notebook_path"] {
            if let value = fields[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func normalizePath(_ path: String) -> String {
        (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).standardizingPath
    }

    private static func extractShellCommand(from fields: [String: Any]?, rawInput: String) -> String {
        if let fields {
            for key in ["command", "cmd", "CommandLine", "script"] {
                if let value = fields[key] as? String, !value.isEmpty { return value }
            }
        }
        return rawInput
    }

    private static func canonicalSignature(tool: String, fields: [String: Any]?, rawInput: String) -> String {
        if let fields {
            var cleaned = fields
            // Strip cosmetic description/summary metadata so functionally identical calls match.
            for metaKey in ["description", "toolSummary", "explanation", "WaitMsBeforeAsync", "timeout", "NotificationTimeoutSeconds"] {
                cleaned.removeValue(forKey: metaKey)
            }
            if let data = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                return tool + "|" + json
            }
        }
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return tool + "|" + trimmed
    }

    private static func isStrictlyReadOnlyShellCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Redirections (except stderr to /dev/null) or subshell scripts may mutate files.
        let withoutDevNull = trimmed
            .replacingOccurrences(of: "2>/dev/null", with: "")
            .replacingOccurrences(of: "2>&1", with: "")
        if withoutDevNull.contains(">") || withoutDevNull.contains("tee ") { return false }

        let segments = withoutDevNull.components(separatedBy: CharacterSet(charactersIn: ";&|\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return false }

        let readOnlyVerbs: Set<String> = [
            "ls", "pwd", "which", "type", "cat", "head", "tail", "wc", "stat", "file",
            "find", "fd", "rg", "grep", "mdfind", "true", "echo", "printf", "uname", "sw_vers"
        ]
        for segment in segments {
            let tokens = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = tokens.first else { continue }
            if first == "git" {
                guard tokens.count >= 2,
                      ["status", "diff", "log", "show", "branch", "rev-parse", "remote"].contains(tokens[1]) else {
                    return false
                }
                continue
            }
            if !readOnlyVerbs.contains(first) { return false }
        }
        return true
    }

    private static func isCodeTextInspectionCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["grep ", "rg ", "git diff", "git log", "git show", "cat ", "sed ", "head ", "tail ", "awk "] {
            if trimmed.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func isPureShellSearchProbe(_ command: String) -> Bool {
        guard !command.isEmpty else { return false }
        let forbidden = [
            "mkdir", "rm ", "cp ", "mv ", "touch ", "chmod ", "chown ", "ln ",
            "pkill", "kill ", "killall", "sleep", "git ", "defaults ", "codesign",
            "xcodebuild", "swift ", "python", "node ", "npm ", "cargo ", "tee "
        ]
        let lower = command.lowercased()
        if forbidden.contains(where: { lower.contains($0) }) { return false }
        let withoutDevNull = command.replacingOccurrences(of: "2>/dev/null", with: "")
        if withoutDevNull.contains(">") { return false }
        for prefix in ["find ", "fd ", "rg ", "grep ", "mdfind ", "locate ", "which "] {
            if lower.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func extractMissingCommand(from line: String) -> String? {
        // Matches: "zsh:1: command not found: rg", "bash: jq: command not found", "rg: command not found"
        if line.contains("command not found") {
            if let range = line.range(of: "command not found:") {
                let name = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if isSimpleIdentifier(name) { return name }
            }
            let parts = line.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            if let idx = parts.firstIndex(of: "command not found"), idx > 0 {
                let candidate = parts[idx - 1].components(separatedBy: .whitespaces).last ?? ""
                if isSimpleIdentifier(candidate) { return candidate }
            }
        }
        // Matches macOS/zsh `which foo` output: "magick not found", "chromium not found"
        if line.hasSuffix(" not found") {
            let prefix = String(line.dropLast(" not found".count))
            if isSimpleIdentifier(prefix) { return prefix }
        }
        if line.hasPrefix("xcrun: error: unable to find utility ") {
            let rest = line.dropFirst("xcrun: error: unable to find utility ".count)
            let token = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).components(separatedBy: CharacterSet(charactersIn: "\"' ,")).first ?? ""
            if isSimpleIdentifier(token) { return token }
        }
        return nil
    }

    private static func extractMissingModule(from line: String) -> String? {
        for prefix in ["ModuleNotFoundError: No module named ", "ImportError: No module named "] {
            if line.hasPrefix(prefix) {
                let mod = line.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
                if !mod.isEmpty, mod.count <= 48 { return mod }
            }
        }
        if line.hasPrefix("Error: Cannot find module ") || line.hasPrefix("Cannot find module ") {
            let parts = line.components(separatedBy: "'")
            if parts.count >= 2, !parts[1].isEmpty, parts[1].count <= 64 { return parts[1] }
        }
        return nil
    }

    private static func extractShellMissingPath(from line: String) -> String? {
        guard line.hasSuffix(": No such file or directory") || line.hasSuffix(": no such file or directory") else {
            return nil
        }
        let shellsAndTools = ["ls", "cat", "cd", "sed", "head", "tail", "stat", "find", "wc", "file", "zsh", "bash", "sh", "python", "python3", "node"]
        let parts = line.components(separatedBy: ":")
        guard parts.count >= 3 else { return nil }
        let firstToken = parts[0].trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).first ?? ""
        guard shellsAndTools.contains(firstToken) else { return nil }
        let pathPart = parts[parts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pathPart.isEmpty else { return nil }
        return (pathPart as NSString).lastPathComponent
    }

    private static func extractParenthesizedMetric(from text: String, marker: String) -> String? {
        guard let range = text.range(of: marker) else { return nil }
        let after = text[range.upperBound...]
        guard let close = after.firstIndex(of: ")") else { return nil }
        let inside = String(after[..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        return inside.isEmpty || inside.count > 48 ? nil : inside
    }

    private static func firstMeaningfulErrorLine(in output: String) -> String? {
        for raw in output.prefix(2048).components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line == "Output:" || line == "Final output:" { continue }
            if line.hasPrefix("Created At:") || line.hasPrefix("Completed At:") { continue }
            return line.count > 72 ? String(line.prefix(72)) + "…" : line
        }
        return nil
    }

    private static func isSimpleIdentifier(_ token: String) -> Bool {
        guard !token.isEmpty, token.count <= 40 else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "."
        }
    }
}
