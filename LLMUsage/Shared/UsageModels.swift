import Foundation

struct TokenUsage: Codable, Equatable, Sendable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheCreate: Int64 = 0
    var cacheRead: Int64 = 0
    var cost: Double = 0
    // Some sources include thought/tool tokens outside the four common buckets.
    var additional: Int64? = nil
    var costIsIncomplete: Bool? = nil
    // Preserve the CLI values so exclusions are reversible without a refetch.
    var reportedAmounts: ReportedUsageAmounts? = nil

    var reported: Self {
        guard let raw = reportedAmounts else { return self }
        return .init(input: raw.input, output: raw.output, cacheCreate: raw.cacheCreate,
                     cacheRead: raw.cacheRead, cost: raw.cost, additional: raw.additional,
                     costIsIncomplete: raw.costIsIncomplete)
    }

    func replacingUsage(with usage: Self) -> Self {
        var result = usage
        if result != reported { result.reportedAmounts = ReportedUsageAmounts(reported) }
        return result
    }

    var total: Int64 { input + output + cacheCreate + cacheRead + (additional ?? 0) }
    var categories: [TokenCategory] { TokenCategory.allCases.filter { $0 != .additional || (additional ?? 0) > 0 } }
    static let zero = TokenUsage()

    static func + (lhs: Self, rhs: Self) -> Self {
        .init(input: lhs.input + rhs.input, output: lhs.output + rhs.output,
              cacheCreate: lhs.cacheCreate + rhs.cacheCreate, cacheRead: lhs.cacheRead + rhs.cacheRead,
              cost: lhs.cost + rhs.cost,
              additional: (lhs.additional ?? 0) + (rhs.additional ?? 0),
              costIsIncomplete: lhs.costIsIncomplete == true || rhs.costIsIncomplete == true)
    }

    func value(for category: TokenCategory) -> Int64 {
        switch category {
        case .input: return input
        case .output: return output
        case .cacheCreate: return cacheCreate
        case .cacheRead: return cacheRead
        case .additional: return additional ?? 0
        }
    }
}

struct ReportedUsageAmounts: Codable, Equatable, Sendable {
    var input: Int64
    var output: Int64
    var cacheCreate: Int64
    var cacheRead: Int64
    var cost: Double
    var additional: Int64?
    var costIsIncomplete: Bool?

    init(_ usage: TokenUsage) {
        input = usage.input; output = usage.output
        cacheCreate = usage.cacheCreate; cacheRead = usage.cacheRead
        cost = usage.cost; additional = usage.additional
        costIsIncomplete = usage.costIsIncomplete
    }
}

enum TokenCategory: String, CaseIterable, Identifiable, Sendable {
    case input, output, cacheCreate, cacheRead, additional
    var id: String { rawValue }
    var title: String {
        switch self {
        case .input: return "Input"
        case .output: return "Output"
        case .cacheCreate: return "Cache create"
        case .cacheRead: return "Cache read"
        case .additional: return "Other tokens"
        }
    }
}

struct ModelUsage: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var usage: TokenUsage
}

struct SessionBackgroundAllocation: Codable, Equatable, Sendable {
    var model: String
    var tokens: Int64
    var cost: Double
    var isDistributedAcrossDays: Bool
    var spanStart: Date? = nil
    var spanEnd: Date? = nil
}

struct SessionBackgroundSummary: Equatable, Sendable {
    var tokens: Int64
    var cost: Double
    var isDistributedAcrossDays: Bool
    var spanStart: Date?
    var spanEnd: Date?
}

struct UsageSession: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var models: [String]
    var usage: TokenUsage
    var lastActivity: Date?
    var activityHasTime: Bool = true
    var projectPath: String?
    var modelBreakdowns: [ModelUsage] = []
    var agent: String? = nil
    var originalID: String? = nil
    var reasoningOutputTokens: Int64? = nil
    var costReasons: [UsageCostReason]? = nil
    var backgroundAllocations: [SessionBackgroundAllocation]? = nil
    var costDiagnostics: [SessionCostDiagnostic]? = nil

    private var excludedBreakdownModels: Set<String> {
        Set(modelBreakdowns.filter { $0.usage.total == 0 && $0.usage.cost == 0 && ($0.usage.reported.total > 0 || $0.usage.reported.cost > 0) }.map(\.id))
    }

    private var isCompletelyExcluded: Bool {
        usage.total == 0 && usage.cost == 0 && usage.costIsIncomplete != true
            && (usage.reported.total > 0 || usage.reported.cost > 0 || usage.reported.costIsIncomplete == true)
    }

    var visibleBackgroundSummary: SessionBackgroundSummary? {
        guard !isCompletelyExcluded, let allocations = backgroundAllocations, !allocations.isEmpty else { return nil }
        let excluded = excludedBreakdownModels
        let active = allocations.filter { !excluded.contains($0.model) && ($0.tokens > 0 || $0.cost > 0) }
        guard !active.isEmpty else { return nil }
        return SessionBackgroundSummary(
            tokens: active.reduce(Int64(0)) { $0 + max(0, $1.tokens) },
            cost: active.reduce(0.0) { $0 + max(0, $1.cost) },
            isDistributedAcrossDays: active.contains(where: \.isDistributedAcrossDays),
            spanStart: active.compactMap(\.spanStart).min(),
            spanEnd: active.compactMap(\.spanEnd).max()
        )
    }

    var visibleCostDiagnostics: [SessionCostDiagnostic] {
        guard usage.costIsIncomplete == true, !isCompletelyExcluded, let diagnostics = costDiagnostics, !diagnostics.isEmpty else { return [] }
        let excluded = excludedBreakdownModels
        return diagnostics.compactMap { item in
            if !item.models.isEmpty {
                let remaining = item.models.filter { !excluded.contains($0) }
                guard !remaining.isEmpty else { return nil }
                var copy = item
                copy.models = remaining
                copy.countedCost = usage.cost
                return copy
            }
            var copy = item
            copy.countedCost = usage.cost
            return copy
        }
    }

    var sourceID: String { agent ?? "claude" }
    var sourceLabel: String { UsageSource.label(sourceID) }
    var rawID: String { originalID ?? id }
    var shortID: String {
        let basename = (rawID as NSString).lastPathComponent
        // Codex rollout paths end in a UUID; a date/"rollout-" prefix is not useful.
        if basename.count >= 36, UUID(uuidString: String(basename.suffix(36))) != nil {
            return UsageFormat.shortID(String(basename.suffix(36)))
        }
        return UsageFormat.shortID(basename.isEmpty ? rawID : basename)
    }
    var modelLabel: String { models.isEmpty ? L10n.text("Модель неизвестна") : models.joined(separator: ", ") }
    var modelProvider: ModelProvider { .resolve(models: models + modelBreakdowns.map(\.id)) }

    var usageComponents: [ModelUsageComponent] {
        let total = modelBreakdowns.reduce(TokenUsage.zero) { $0 + $1.usage.reported }
        if !modelBreakdowns.isEmpty,
           TokenCategory.allCases.allSatisfy({ total.value(for: $0) == usage.reported.value(for: $0) }),
           abs(total.cost - usage.reported.cost) < 0.001 {
            return modelBreakdowns.map {
                .init(models: $0.id.isEmpty ? models : [$0.id], usage: $0.usage.reported)
            }
        }
        return [.init(models: Array(Set(models + modelBreakdowns.map(\.id))).filter { !$0.isEmpty }, usage: usage.reported)]
    }

    func applyingExclusions(_ policy: ModelExclusionPolicy) -> Self {
        var result = self
        result.usage = usage.reported
        result.modelBreakdowns = modelBreakdowns.map { .init(id: $0.id, usage: $0.usage.reported) }
        let components = usageComponents
        guard components.flatMap(\.models).contains(where: { !policy.includes($0) }) else { return result }
        result.usage = usage.replacingUsage(with: components.reduce(.zero) { $0 + $1.usage(applying: policy) })
        result.modelBreakdowns = modelBreakdowns.map { part in
            var adjusted = part
            let component = ModelUsageComponent(models: part.id.isEmpty ? models : [part.id], usage: part.usage.reported)
            adjusted.usage = part.usage.replacingUsage(with: component.usage(applying: policy))
            return adjusted
        }
        return result
    }
}

/// Model branding is independent of the CLI agent. The explicit tgpt prefix
/// identifies T-Bank; other models follow their family, including through routers.
enum ModelProvider: String, CaseIterable, Sendable {
    case anthropic, openai, google, zai, deepseek, qwen, moonshot, minimax, mistral, meta, tbank, custom, mixed

    static var brandedCases: [Self] { allCases.filter { $0 != .custom && $0 != .mixed } }

    var title: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .google: return "Google"
        case .zai: return "Z.AI"
        case .deepseek: return "DeepSeek"
        case .qwen: return "Qwen"
        case .moonshot: return "Moonshot AI"
        case .minimax: return "MiniMax"
        case .mistral: return "Mistral AI"
        case .meta: return "Meta"
        case .tbank: return L10n.text("Т-Банк")
        case .custom: return L10n.text("Другой или неизвестный провайдер")
        case .mixed: return L10n.text("Несколько провайдеров")
        }
    }

    static func resolve(models: [String]) -> Self {
        let providers = logos(models: models)
        return providers.count > 1 ? .mixed : providers[0]
    }

    /// Stable, deduplicated logos, retaining unknown models in mixed sessions.
    /// Empty entries are absent metadata, not an extra unknown model.
    static func logos(models: [String]) -> [Self] {
        let names = models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        let providers = Set(names.map(provider(for:)))
        return providers.isEmpty ? [.custom] : allCases.filter { providers.contains($0) }
    }

    private static func provider(for name: String) -> Self {
        // User-defined branding has priority even for tgpt/gpt-… or tgpt/claude-….
        if name.hasPrefix("tgpt") { return .tbank }
        // Whole family prefixes support router/author namespaces and Bedrock IDs.
        // Numeric suffixes also cover compact identifiers such as glm4.7 and qwen3.
        let modelName = String(name.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
        let range = NSRange(modelName.startIndex..., in: modelName)
        return families.first { $0.regex.firstMatch(in: modelName, range: range) != nil }?.provider ?? .custom
    }

    private static let families: [(provider: Self, regex: NSRegularExpression)] = [
        (.anthropic, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:claude|opus|sonnet|haiku)(?:$|[-_. ])"#)),
        (.openai, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:gpt|chatgpt|o[1-9][0-9]*)(?:$|[-_. ])"#)),
        (.google, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:gemini|gemma|learnlm|genie)(?:$|[-_. ]|[0-9])"#)),
        (.zai, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:glm|chatglm)(?:$|[-_. ]|[0-9])"#)),
        (.deepseek, try! NSRegularExpression(pattern: #"(?:^|[/.:])deepseek(?:$|[-_.])"#)),
        (.qwen, try! NSRegularExpression(pattern: #"(?:^|[/.:])qwen(?:$|[-_.]|[0-9])"#)),
        (.moonshot, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:kimi|moonshot)(?:$|[-_.])"#)),
        (.minimax, try! NSRegularExpression(pattern: #"(?:^|[/.:])minimax(?:$|[-_.])"#)),
        (.mistral, try! NSRegularExpression(pattern: #"(?:^|[/.:])(?:mistral|mixtral|ministral|codestral|devstral|magistral|pixtral)(?:$|[-_.])"#)),
        (.meta, try! NSRegularExpression(pattern: #"(?:^|[/.:])llama(?:$|[-_.]|[0-9])"#))
    ]
}

/// Exact, case-insensitive model-name overrides take precedence over provider defaults.
struct ModelExclusionPolicy: Codable, Equatable, Sendable {
    var overrides: [String: Bool] = [:] // true means include tokens and cost
    private static let excludedVendors: Set<String> = ["zai", "z-ai", "z.ai", "zhipu", "zhipuai"]
    private static let glmRegex = try! NSRegularExpression(pattern: #"^glm(?:$|[-_.]?[0-9])"#)

    static func key(_ model: String) -> String { model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    func includes(_ model: String) -> Bool {
        let name = Self.key(model)
        if let included = overrides[name] { return included }
        let parts = name.split(whereSeparator: { $0 == "/" || $0 == ":" }).map(String.init)
        if parts.contains(where: { Self.excludedVendors.contains($0) }) { return false }
        let modelName = parts.last ?? name
        return Self.glmRegex.firstMatch(in: modelName, range: NSRange(modelName.startIndex..., in: modelName)) == nil
    }
}

/// Rates in USD per 1M tokens. Keeping `isUserModified` separate from built-in defaults
/// allows future app releases to update default corporate tariffs without overwriting user edits.
struct CustomModelTariff: Codable, Equatable, Sendable {
    var inputPerMillion: Double = 0
    var outputPerMillion: Double = 0
    var cacheReadPerMillion: Double = 0
    var cacheWritePerMillion: Double = 0
    var thoughtsPerMillion: Double? = nil
    var isUserModified: Bool = false

    static let free = Self(
        inputPerMillion: 0,
        outputPerMillion: 0,
        cacheReadPerMillion: 0,
        cacheWritePerMillion: 0,
        thoughtsPerMillion: 0,
        isUserModified: false
    )

    static let maximumPerMillion: Double = 1_000_000

    var isValid: Bool {
        let base = [inputPerMillion, outputPerMillion, cacheReadPerMillion, cacheWritePerMillion]
        guard base.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= Self.maximumPerMillion }) else { return false }
        if let thoughts = thoughtsPerMillion {
            guard thoughts.isFinite && thoughts >= 0 && thoughts <= Self.maximumPerMillion else { return false }
        }
        return true
    }

    var isZero: Bool {
        inputPerMillion == 0 && outputPerMillion == 0 && cacheReadPerMillion == 0
            && cacheWritePerMillion == 0 && (thoughtsPerMillion ?? 0) == 0
    }

    var effectiveThoughtsPerMillion: Double {
        thoughtsPerMillion ?? outputPerMillion
    }

    func cost(for usage: TokenUsage) -> Double {
        let inputCost = Double(max(0, usage.input)) * (inputPerMillion / 1_000_000.0)
        let outputCost = Double(max(0, usage.output)) * (outputPerMillion / 1_000_000.0)
        let cacheReadCost = Double(max(0, usage.cacheRead)) * (cacheReadPerMillion / 1_000_000.0)
        let cacheWriteCost = Double(max(0, usage.cacheCreate)) * (cacheWritePerMillion / 1_000_000.0)
        let thoughtsCost = Double(max(0, usage.additional ?? 0)) * (effectiveThoughtsPerMillion / 1_000_000.0)
        let total = inputCost + outputCost + cacheReadCost + cacheWriteCost + thoughtsCost
        return total.isFinite && total >= 0 ? total : 0
    }

    var ccusageOverrideRates: [String: Double] {
        let input = inputPerMillion / 1_000_000.0
        let output = outputPerMillion / 1_000_000.0
        let cacheRead = cacheReadPerMillion / 1_000_000.0
        let cacheWrite = cacheWritePerMillion / 1_000_000.0
        return [
            "inputCostPerToken": input,
            "outputCostPerToken": output,
            "cacheReadInputTokenCost": cacheRead,
            "cacheCreationInputTokenCost": cacheWrite,
            "inputCostPerTokenAbove200kTokens": input,
            "outputCostPerTokenAbove200kTokens": output,
            "cacheReadInputTokenCostAbove200kTokens": cacheRead,
            "cacheCreationInputTokenCostAbove200kTokens": cacheWrite
        ]
    }
}

struct CustomPricingPolicy: Codable, Equatable, Sendable {
    static let tgptPrefix = "tgpt"
    static let builtInPrefixDefaults: [String: CustomModelTariff] = [tgptPrefix: .free]
    static let builtInModelDefaults: [String: CustomModelTariff] = [:]
    static let presetTGPTModels: [String] = [
        "tgpt/qwen35-397b-a17b-fp8",
        "tgpt/qwen36-35b-a3b-fp8",
        "tgpt/deepseek-v4-flash-0731"
    ]
    static let `default` = Self()

    var prefixOverrides: [String: CustomModelTariff] = [:]
    var modelOverrides: [String: CustomModelTariff] = [:]
    var disabledPrefixes: Set<String> = []

    var hasExplicitOverrides: Bool {
        !prefixOverrides.isEmpty || !modelOverrides.isEmpty || !disabledPrefixes.isEmpty
    }

    static func normalizeModelKey(_ model: String) -> String {
        model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizePrefixKey(_ prefix: String) -> String {
        var cleaned = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleaned.hasSuffix("*") { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned == "tgpt/" || cleaned == "tgpt" { return tgptPrefix }
        return cleaned
    }

    static func isTGPTModel(_ model: String) -> Bool {
        normalizeModelKey(model).hasPrefix(tgptPrefix)
    }

    var effectivePrefixes: [String: CustomModelTariff] {
        var merged = Self.builtInPrefixDefaults
        for (rawKey, tariff) in prefixOverrides where tariff.isValid {
            let key = Self.normalizePrefixKey(rawKey)
            if !key.isEmpty { merged[key] = tariff }
        }
        for disabled in disabledPrefixes {
            merged.removeValue(forKey: Self.normalizePrefixKey(disabled))
        }
        return merged
    }

    var effectiveModelOverrides: [String: CustomModelTariff] {
        var merged = Self.builtInModelDefaults
        for (rawKey, tariff) in modelOverrides where tariff.isValid {
            let key = Self.normalizeModelKey(rawKey)
            if !key.isEmpty { merged[key] = tariff }
        }
        return merged
    }

    func hasDirectModelOverride(_ model: String) -> Bool {
        let key = Self.normalizeModelKey(model)
        return modelOverrides[key]?.isValid == true || Self.builtInModelDefaults[key]?.isValid == true
    }

    func matchingPrefix(for model: String) -> (prefix: String, tariff: CustomModelTariff)? {
        let key = Self.normalizeModelKey(model)
        guard !key.isEmpty else { return nil }
        let ordered = effectivePrefixes.sorted {
            $0.key.count == $1.key.count ? $0.key < $1.key : $0.key.count > $1.key.count
        }
        for (prefix, tariff) in ordered where tariff.isValid {
            if key.hasPrefix(prefix) { return (prefix, tariff) }
        }
        return nil
    }

    func tariff(for model: String) -> CustomModelTariff? {
        let key = Self.normalizeModelKey(model)
        guard !key.isEmpty else { return nil }
        if let exact = modelOverrides[key], exact.isValid { return exact }
        if let builtIn = Self.builtInModelDefaults[key], builtIn.isValid { return builtIn }
        return matchingPrefix(for: key)?.tariff
    }

    func overridesMap(for candidateModels: Set<String> = []) -> [String: [String: Double]] {
        var result: [String: [String: Double]] = [:]
        for (key, tariff) in effectiveModelOverrides where tariff.isValid {
            result[key] = tariff.ccusageOverrideRates
        }
        let candidates = candidateModels.union(Self.presetTGPTModels)
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let tariff = tariff(for: trimmed) else { continue }
            let rates = tariff.ccusageOverrideRates
            result[trimmed] = rates
            result[Self.normalizeModelKey(trimmed)] = rates
        }
        return result
    }

    /// Ensures prefix-matched models (such as newly discovered `tgpt/...` IDs) and any
    /// unpriced custom-tariff models receive exact costs even if they were unknown before the CLI ran.
    func applying(to snapshot: UsageSnapshot, includeDirectOverrides: Bool = false) -> UsageSnapshot {
        var updated = snapshot
        updated.sessions = snapshot.sessions.map { applying(to: $0, includeDirectOverrides: includeDirectOverrides) }
        return updated
    }

    func applying(to session: UsageSession, includeDirectOverrides: Bool = false) -> UsageSession {
        let allModels = session.models + session.modelBreakdowns.map(\.id)
        guard allModels.contains(where: { tariff(for: $0) != nil }) else { return session }
        var result = session
        if !result.modelBreakdowns.isEmpty {
            var changed = false
            for idx in result.modelBreakdowns.indices {
                let modelID = result.modelBreakdowns[idx].id
                guard let tariff = tariff(for: modelID) else { continue }
                if includeDirectOverrides || !hasDirectModelOverride(modelID) || result.modelBreakdowns[idx].usage.costIsIncomplete == true {
                    var partUsage = result.modelBreakdowns[idx].usage.reported
                    partUsage.cost = tariff.cost(for: partUsage)
                    partUsage.costIsIncomplete = false
                    result.modelBreakdowns[idx].usage = partUsage
                    changed = true
                }
            }
            if changed {
                let wasIncomplete = result.usage.costIsIncomplete == true
                let otherReasons = (result.costReasons ?? []).filter { $0 != .missingPrice }
                let stillMissingPrice = result.modelBreakdowns.contains { $0.usage.costIsIncomplete == true }
                var sum = result.modelBreakdowns.reduce(TokenUsage.zero) { $0 + $1.usage }
                var remainingReasons = otherReasons
                if stillMissingPrice { remainingReasons.append(.missingPrice) }
                remainingReasons = Array(Set(remainingReasons)).sorted { $0.rawValue < $1.rawValue }
                sum.costIsIncomplete = !remainingReasons.isEmpty || (wasIncomplete && result.costReasons == nil && stillMissingPrice)
                result.usage = sum
                result.costReasons = remainingReasons.isEmpty ? nil : remainingReasons
                if sum.costIsIncomplete != true {
                    result.costDiagnostics = nil
                } else if let diagnostics = result.costDiagnostics {
                    let unpricedParts = result.modelBreakdowns.filter { $0.usage.costIsIncomplete == true }
                    let unpricedModels = Set(unpricedParts.map(\.id).filter { !$0.isEmpty })
                    let unpricedTokens = unpricedParts.reduce(Int64(0)) { $0 + $1.usage.total }
                    result.costDiagnostics = diagnostics.compactMap { diag in
                        guard diag.reason == .missingPrice else {
                            var copy = diag
                            copy.countedCost = max(0, sum.cost)
                            return copy
                        }
                        guard stillMissingPrice else { return nil }
                        var copy = diag
                        copy.models = Array(unpricedModels).sorted()
                        copy.unpricedTokens = max(0, unpricedTokens)
                        copy.countedCost = max(0, sum.cost)
                        return copy
                    }
                    if result.costDiagnostics?.isEmpty == true { result.costDiagnostics = nil }
                }
            }
        } else if result.models.count == 1, let modelID = result.models.first, let tariff = tariff(for: modelID) {
            if includeDirectOverrides || !hasDirectModelOverride(modelID) || result.usage.costIsIncomplete == true {
                var raw = result.usage.reported
                raw.cost = tariff.cost(for: raw)
                let otherReasons = (result.costReasons ?? []).filter { $0 != .missingPrice }
                raw.costIsIncomplete = !otherReasons.isEmpty
                result.usage = raw
                result.costReasons = otherReasons.isEmpty ? nil : otherReasons
                if raw.costIsIncomplete != true { result.costDiagnostics = nil }
            }
        }
        return result
    }

    var fingerprint: String? {
        guard hasExplicitOverrides else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "custom" }
        return data.base64EncodedString()
    }
}

/// Raw model allocations also travel with historical daily totals.
struct ModelUsageComponent: Codable, Equatable, Sendable {
    var models: [String]
    var reportedUsage: TokenUsage

    init(models: [String], usage: TokenUsage) {
        self.models = models
        reportedUsage = usage.reported
    }

    func usage(applying policy: ModelExclusionPolicy) -> TokenUsage {
        let excluded = models.filter { !policy.includes($0) }.count
        if excluded == 0 { return reportedUsage }
        // Without a complete breakdown, exclude this allocation as a whole.
        // An intentional exclusion is not a missing-price error.
        return .zero
    }
}

enum UsageSource {
    static func label(_ id: String, language: InterfaceLanguage? = nil) -> String {
        ["claude": "Claude Code", "codex": "Codex", "opencode": "OpenCode", "amp": "Amp",
         "droid": "Droid", "codebuff": "Codebuff", "hermes": "Hermes", "pi": "pi-agent",
         "goose": "Goose", "kilo": "Kilo", "copilot": "GitHub Copilot", "gemini": "Gemini CLI",
         "antigravity": "Antigravity", "kimi": "Kimi", "qwen": "Qwen", "nessy": "Nessy",
         "openclaw": "OpenClaw", "grok": "Grok Build", "zcode": "ZCode"][id] ?? id
    }

    static func sessionID(agent: String, rawID: String) -> String {
        let encoded = Data(rawID.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(agent):\(encoded)"
    }
}

struct SourceSummary: Identifiable, Equatable, Sendable {
    var id: String
    var usage: TokenUsage
    var sessionCount: Int
    var label: String { UsageSource.label(id) }
}

struct UsageDay: Codable, Equatable, Hashable, Sendable {
    var date: Date
    var timezone: String

    init(date: Date = Date(), timezone: String = "UTC") {
        let zone = TimeZone(identifier: timezone) ?? TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.date = calendar.startOfDay(for: date)
        self.timezone = TimeZone(identifier: timezone) == nil ? "UTC" : timezone
    }

    var key: String { UsageFormat.dayKey(date, timezone: timezone) }
    var cacheKey: String { "\(key)|\(timezone)" }
    var end: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timezone)!
        return calendar.date(byAdding: .day, value: 1, to: date)!
    }
    func adding(days: Int) -> Self {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timezone)!
        return .init(date: calendar.date(byAdding: .day, value: days, to: date)!, timezone: timezone)
    }
    func isToday(now: Date = Date()) -> Bool { key == Self(date: now, timezone: timezone).key }
    func label(now: Date = Date()) -> String {
        let today = Self(date: now, timezone: timezone)
        if key == today.key { return L10n.text("Сегодня, \(timezone)") }
        if key == today.adding(days: -1).key { return L10n.text("Вчера, \(timezone)") }
        return "\(UsageFormat.date(date, timezone: timezone)), \(timezone)"
    }

    func spendingTitle(now: Date = Date()) -> String {
        let today = Self(date: now, timezone: timezone)
        if self == today { return L10n.text("Расходы за сегодня") }
        if self == today.adding(days: -1) { return L10n.text("Расходы за вчера") }
        return UsageFormat.date(date, timezone: timezone)
    }
}

struct UsageSnapshot: Codable, Equatable, Sendable {
    var schemaVersion = 2
    var dataContext: UsageDataContext? = nil
    var generatedAt: Date
    var day: UsageDay
    var sessions: [UsageSession]
    var pricingKey: String? = nil
    // Derived totals prevent a stale or inconsistent CLI totals object from contradicting rows.
    var totals: TokenUsage { sessions.reduce(.zero) { $0 + $1.usage } }
    var costReasons: [UsageCostReason] {
        Array(Set(sessions.filter { $0.usage.costIsIncomplete == true }.flatMap { $0.costReasons ?? [] }))
            .sorted { $0.rawValue < $1.rawValue }
    }
    var distributedBackgroundCost: Double {
        sessions.reduce(0.0) { acc, session in
            guard let bg = session.visibleBackgroundSummary, bg.isDistributedAcrossDays else { return acc }
            return acc + bg.cost
        }
    }
    var topModel: String { modelSummaries.first?.id ?? "—" }
    var sortedSessions: [UsageSession] { SessionSort.tokens.sorted(sessions) }

    func applyingExclusions(_ policy: ModelExclusionPolicy) -> Self {
        var result = self
        result.sessions = sessions.map { $0.applyingExclusions(policy) }
        return result
    }

    func filtered(source: String) -> Self {
        guard !source.isEmpty else { return self }
        var result = self
        result.sessions = sessions.filter { $0.sourceID == source }
        return result
    }

    var sourceSummaries: [SourceSummary] {
        Dictionary(grouping: sessions, by: \.sourceID).map { id, rows in
            SourceSummary(id: id, usage: rows.reduce(.zero) { $0 + $1.usage }, sessionCount: rows.count)
        }.sorted { $0.usage.cost == $1.usage.cost ? $0.id < $1.id : $0.usage.cost > $1.usage.cost }
    }

    func isStale(now: Date = Date(), interval: TimeInterval = 180) -> Bool {
        now >= UsageHealth.staleDate(generatedAt: generatedAt, interval: interval) || !day.isToday(now: now)
    }

    func canReuse(for requestedDay: UsageDay, now: Date, liveInterval: TimeInterval) -> Bool {
        guard day == requestedDay, generatedAt <= now else { return false }
        if day.isToday(now: now) { return now.timeIntervalSince(generatedAt) < liveInterval }
        return generatedAt >= day.end && now.timeIntervalSince(generatedAt) < UsageHistory.completedDayRefreshInterval
    }

    var modelSummaries: [ModelSummary] {
        var totals: [String: TokenUsage] = [:]
        var ids: [String: Set<String>] = [:]
        for session in sessions {
            // Never attribute all session tokens to EACH model of a mixed session.
            // Incomplete breakdowns stay together, with an explicit composite label.
            let breakdownTotal = session.modelBreakdowns.reduce(TokenUsage.zero) { $0 + $1.usage }
            let complete = !session.modelBreakdowns.isEmpty
                && TokenCategory.allCases.allSatisfy { breakdownTotal.value(for: $0) == session.usage.value(for: $0) }
                && abs(breakdownTotal.cost - session.usage.cost) < 0.001
            let parts = complete ? session.modelBreakdowns : [ModelUsage(id: session.modelLabel, usage: session.usage)]
            for part in parts {
                totals[part.id, default: .zero] = totals[part.id, default: .zero] + part.usage
                ids[part.id, default: []].insert(session.id)
            }
        }
        return totals.map { ModelSummary(id: $0.key, usage: $0.value, sessionCount: ids[$0.key]?.count ?? 0) }
            .sorted { $0.usage.total == $1.usage.total ? $0.id < $1.id : $0.usage.total > $1.usage.total }
    }

    /// Reference-only rows for Models. Accounted totals and other screens keep modelSummaries.
    func reportedModelSummaries(applying policy: ModelExclusionPolicy) -> [ModelSummary] {
        var summaries: [String: ModelSummary] = [:]
        var sessionIDs: [String: Set<String>] = [:]
        for session in sessions {
            // Completeness is checked against raw values, before exclusions can turn both sides into zero.
            for component in session.usageComponents {
                let names = Array(Set(component.models)).sorted()
                let id = names.joined(separator: ", ")
                var summary = summaries[id] ?? ModelSummary(id: id, usage: .zero, sessionCount: 0,
                    isExcluded: names.contains { !policy.includes($0) })
                summary.usage = summary.usage + component.reportedUsage
                sessionIDs[id, default: []].insert(session.id)
                summary.sessionCount = sessionIDs[id]?.count ?? 0
                summary.sources = Array(Set(summary.sources + [session.sourceID])).sorted()
                summaries[id] = summary
            }
        }
        return summaries.values.sorted { $0.usage.cost == $1.usage.cost ? $0.id < $1.id : $0.usage.cost > $1.usage.cost }
    }
}

struct ModelSummary: Identifiable, Equatable, Sendable {
    var title: String { id.isEmpty ? L10n.text("Модель неизвестна") : id }
    var id: String
    var usage: TokenUsage
    var sessionCount: Int
    var isExcluded = false
    var sources: [String] = []
}

enum SessionSort: String, CaseIterable, Identifiable, Sendable {
    case tokens = "По токенам", cost = "По стоимости", activity = "По активности"
    case output = "По Output", cacheRead = "По Cache read"
    var id: String { rawValue }
    var title: String { L10n.key(rawValue) }
    static let compactCases: [Self] = [.cost, .tokens, .activity]
    static let compactLimit = 3
    var metricTitle: String {
        switch self {
        case .cost: return L10n.text("Стоимость")
        case .tokens: return L10n.text("Токены")
        case .activity: return L10n.text("Активность")
        case .output: return "Output"
        case .cacheRead: return "Cache read"
        }
    }
    var heading: String {
        switch self {
        case .cost: return L10n.text("Основные расходы")
        case .tokens: return L10n.text("Больше всего токенов")
        case .activity: return L10n.text("Последняя активность")
        case .output, .cacheRead: return L10n.text("Все сессии")
        }
    }
    var orderDescription: String {
        self == .activity ? L10n.text("Сначала недавние") : L10n.text("По убыванию")
    }
    /// Rank the entire filtered report before applying the compact row limit.
    func topSessions(in snapshot: UsageSnapshot) -> [UsageSession] {
        Array(sorted(snapshot.sessions).prefix(Self.compactLimit))
    }
    func sorted(_ sessions: [UsageSession]) -> [UsageSession] {
        sessions.sorted { a, b in
            let left: Double, right: Double
            switch self {
            case .tokens: (left, right) = (Double(a.usage.total), Double(b.usage.total))
            case .cost: (left, right) = (a.usage.cost, b.usage.cost)
            case .activity: (left, right) = (a.lastActivity?.timeIntervalSince1970 ?? 0, b.lastActivity?.timeIntervalSince1970 ?? 0)
            case .output: (left, right) = (Double(a.usage.output), Double(b.usage.output))
            case .cacheRead: (left, right) = (Double(a.usage.cacheRead), Double(b.usage.cacheRead))
            }
            return left == right ? a.id < b.id : left > right
        }
    }
}

enum UsageError: Error, LocalizedError, Codable, Equatable, Sendable {
    case missingExecutable
    case runtimeConsentRequired
    case runtimeUnavailable
    case maintenanceInProgress
    case invalidPath(String)
    case processFailed(Int32, String)
    case timedOut
    case malformedJSON(String)
    case sharedContainer(String)
    case outputTooLarge

    var errorDescription: String? { localizedDescription(language: nil) }
    func localizedDescription(language: InterfaceLanguage?) -> String {
        switch self {
        case .runtimeConsentRequired: return L10n.text("Подключите встроенный ccusage", language: language)
        case .runtimeUnavailable: return L10n.text("Встроенный ccusage повреждён или недоступен", language: language)
        case .maintenanceInProgress: return L10n.text("Подготовка обновления приложения", language: language)
        case .missingExecutable: return L10n.text("ccusage не найден", language: language)
        case .invalidPath: return L10n.text("Проверьте путь к ccusage", language: language)
        case .processFailed: return L10n.text("Не удалось получить статистику", language: language)
        case .timedOut: return L10n.text("ccusage не ответил вовремя", language: language)
        case .malformedJSON: return L10n.text("Не удалось прочитать ответ ccusage", language: language)
        case .sharedContainer: return L10n.text("Общее хранилище виджета недоступно", language: language)
        case .outputTooLarge: return L10n.text("Ответ ccusage слишком большой", language: language)
        }
    }
    var recovery: String {
        switch self {
        case .runtimeConsentRequired: return L10n.text("Откройте настройки и разрешите использование встроенного компонента. Node.js и npm не нужны.")
        case .runtimeUnavailable: return L10n.text("Установите целый релиз LLM Usage заново. Последние успешные данные сохранены.")
        case .maintenanceInProgress: return L10n.text("Расчёты продолжатся после обновления приложения.")
        case .missingExecutable, .invalidPath: return L10n.text("Установите ccusage или укажите путь к существующему executable.")
        case .processFailed, .timedOut: return L10n.text("Проверьте ccusage в настройках и повторите обновление. Последние успешные данные сохранены.")
        case .malformedJSON: return L10n.text("Проверьте версию ccusage. Подробности доступны в настройках.")
        case .sharedContainer: return SharedConfiguration.usesLocalWidgetStorage
            ? L10n.text("Переустановите приложение вместе с расширением и повторите обновление данных.")
            : L10n.text("Проверьте Signing Team и одинаковый App Group у приложения и расширения.")
        case .outputTooLarge: return L10n.text("Выберите другой день или проверьте executable в настройках.")
        }
    }
    var details: String {
        switch self {
        case .invalidPath(let path): return path
        case .processFailed(let code, let stderr): return L10n.text("Код выхода: \(code)\n\(stderr)")
        case .malformedJSON(let message), .sharedContainer(let message): return L10n.key(message)
        default: return errorDescription ?? ""
        }
    }
}
