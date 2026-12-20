import SwiftUI
import AppKit

enum TranscriptToolDiagnosticsMode: String, CaseIterable, Identifiable {
    case all, issues
    var id: String { rawValue }
}

enum TranscriptToolIssueStyle {
    static func tint(for kind: TranscriptToolIssue.Kind) -> Color {
        if kind == .explicitError { return .orange }
        return Color(nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(srgbRed: 0.95, green: 0.72, blue: 0.24, alpha: 1.0)
            }
            return NSColor(srgbRed: 0.74, green: 0.43, blue: 0.04, alpha: 1.0)
        })
    }
}

struct TranscriptToolIssueBadge: View {
    var issue: TranscriptToolIssue

    private var tint: Color {
        TranscriptToolIssueStyle.tint(for: issue.kind)
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: issue.kind.symbol)
                .font(.system(size: 9, weight: .semibold))
            Text(issue.kind.shortBadgeTitle)
                .font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.28)))
        .fixedSize()
        .help(issue.reason)
        .accessibilityLabel(issue.kind.title + ": " + issue.reason)
        .background {
            if ManualReviewController.active != nil {
                TelemetryReviewProbe(kind: "tool-issue-badge", text: issue.kind.rawValue)
            }
        }
    }
}

struct TranscriptToolIssueBanner: View {
    var issue: TranscriptToolIssue
    var jump: (String) -> Void

    private var tint: Color {
        TranscriptToolIssueStyle.tint(for: issue.kind)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: issue.kind.symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint)
            Text(issue.reason)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dupID = issue.duplicateEventID, let dupNum = issue.duplicateCallNumber {
                Button(L10n.text("К #\(dupNum)")) {
                    jump(dupID)
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5, weight: .medium))
                .fixedSize()
                .help(L10n.text("Перейти к исходному вызову #\(dupNum)"))
            }
            if issue.estimatedContextTokens > 0 {
                Text(L10n.text("≈ \(UsageFormat.tokens(issue.estimatedContextTokens)) ток."))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(L10n.text("Оценка объёма аргументов и ответа, добавленного в контекст сессии"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.18)))
    }
}

struct TranscriptToolWasteOverviewCard: View {
    var waste: TranscriptToolWasteSummary
    @Binding var mode: TranscriptToolDiagnosticsMode
    @Binding var selectedKind: TranscriptToolIssue.Kind?

    private let amber = TranscriptToolIssueStyle.tint(for: .contextBloat)

    private var sharePercent: Int {
        guard let share = waste.issueShare else { return 0 }
        return Int((share * 100).rounded())
    }

    var body: some View {
        if waste.totalToolCalls > 0 {
            if waste.flaggedCount == 0 {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 12))
                    Text(L10n.text("Проблемных и холостых вызовов не обнаружено"))
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Text(L10n.text("Вызовов: \(waste.totalToolCalls)"))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.green.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.green.opacity(0.18)))
                .padding(.bottom, 14)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 10) {
                            headerTitle
                            Spacer(minLength: 8)
                            modeToggle
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            headerTitle
                            modeToggle
                        }
                    }

                    metricsGrid

                    if !waste.categories.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                categoryPill(
                                    title: L10n.text("Все (\(waste.flaggedCount))"),
                                    symbol: "square.grid.2x2",
                                    tint: .accentColor,
                                    isSelected: mode == .issues && selectedKind == nil
                                ) {
                                    selectedKind = nil
                                    mode = .issues
                                }

                                ForEach(waste.categories) { cat in
                                    let tint = TranscriptToolIssueStyle.tint(for: cat.kind)
                                    categoryPill(
                                        title: "\(cat.kind.shortBadgeTitle) · \(cat.count)",
                                        symbol: cat.kind.symbol,
                                        tint: tint,
                                        isSelected: mode == .issues && selectedKind == cat.kind
                                    ) {
                                        if mode == .issues && selectedKind == cat.kind {
                                            selectedKind = nil
                                        } else {
                                            selectedKind = cat.kind
                                            mode = .issues
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .background(amber.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(amber.opacity(0.22)))
                .padding(.bottom, 14)
                .background {
                    if ManualReviewController.active != nil {
                        TelemetryReviewProbe(
                            kind: "tool-waste-overview",
                            text: mode.rawValue,
                            value: waste.flaggedCount,
                            action: { mode = mode == .issues ? .all : .issues }
                        )
                    }
                }
            }
        }
    }

    private var headerTitle: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(amber)
            Text(L10n.text("Потери и неэффективные вызовы"))
                .font(.system(size: 12.5, weight: .semibold))
                .fixedSize()
            Text(L10n.text("\(waste.flaggedCount) из \(waste.totalToolCalls) (\(sharePercent)%)"))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var modeToggle: some View {
        HStack(spacing: 5) {
            modePill(
                title: L10n.text("Все инструменты"),
                active: mode == .all
            ) {
                mode = .all
            }
            modePill(
                title: L10n.text("Потери и ошибки (\(waste.flaggedCount))"),
                active: mode == .issues
            ) {
                mode = .issues
            }
        }
    }

    private func modePill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    active ? Color.primary.opacity(0.09) : Color.primary.opacity(0.03),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(active ? Color.primary.opacity(0.20) : Color.primary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func categoryPill(
        title: String,
        symbol: String,
        tint: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(isSelected ? tint : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(isSelected ? tint.opacity(0.14) : Color.primary.opacity(0.035), in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? tint.opacity(0.35) : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var metricsGrid: some View {
        let columns = [GridItem(.adaptive(minimum: 175, maximum: 280), spacing: 12, alignment: .leading)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Холостые шаги (прямые потери)"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if waste.pureWasteRequestCount > 0 {
                    let costPart = waste.pureWasteUsage.costIsIncomplete == true
                        ? L10n.text("Шагов: \(waste.pureWasteRequestCount)")
                        : TranscriptUsageFormat.cost(waste.pureWasteUsage)
                    Text(L10n.text("\(costPart) · \(UsageFormat.tokens(waste.pureWasteUsage.total)) ток."))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                } else {
                    Text(L10n.text("Нет чисто холостых шагов"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if waste.mixedAffectedRequestCount > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Смешанные шаги с потерями"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(L10n.text("\(waste.mixedAffectedRequestCount) шагов · \(UsageFormat.tokens(waste.mixedAffectedUsage.total)) ток."))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Мусор в контексте"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(L10n.text("≈ \(UsageFormat.tokens(waste.estimatedContextBloatTokens)) ток."))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                    if waste.softIssueCount > 0 {
                        Text("· " + L10n.text("Тихих потерь: \(waste.softIssueCount)"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
            }
        }
    }
}

struct TranscriptFlaggedToolListView: View {
    var calls: [TranscriptFlaggedToolCall]
    var jump: (String) -> Void

    var body: some View {
        ForEach(calls) { call in
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    Text("#\(call.callNumber)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Text(call.toolName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    TranscriptToolIssueBadge(issue: call.issue)
                    if let summary = call.summary {
                        Text(summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Button { jump(call.id) } label: {
                        Image(systemName: "arrow.up.forward")
                            .frame(width: 26, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.text("Перейти к вызову"))
                    .accessibilityLabel(L10n.text("Перейти к вызову") + ": " + call.toolName)
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(call.issue.reason)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    if call.isPureWasteTurn && call.turnUsage.total > 0 {
                        let costLabel = call.turnUsage.costIsIncomplete == true
                            ? "\(UsageFormat.tokens(call.turnUsage.total)) tok."
                            : TranscriptUsageFormat.cost(call.turnUsage)
                        Text(L10n.text("Холостой шаг · \(costLabel)"))
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.orange)
                            .fixedSize()
                    }
                    if call.issue.estimatedContextTokens > 0 {
                        Text(L10n.text("≈ \(UsageFormat.tokens(call.issue.estimatedContextTokens)) ток. в контекст"))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }

                if call.model != nil || call.effort != nil || call.origin != nil {
                    HStack(spacing: 6) {
                        if let model = call.model, !model.isEmpty {
                            TranscriptModelChip(model: model)
                        }
                        if let effort = call.effort, !effort.isEmpty {
                            TranscriptEffortBadge(effort: effort)
                        }
                        if let origin = call.origin {
                            TranscriptSubagentChip(origin: origin)
                        }
                        if let dupID = call.issue.duplicateEventID, let dupNum = call.issue.duplicateCallNumber {
                            Button(L10n.text("К #\(dupNum)")) {
                                jump(dupID)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 10.5))
                        }
                    }
                }
            }
            .padding(.vertical, 12)
            Divider()
        }
    }
}
