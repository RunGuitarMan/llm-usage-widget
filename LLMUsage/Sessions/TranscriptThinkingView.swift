import SwiftUI

struct TranscriptEffortBadge: View {
    var effort: String

    private var normalized: String {
        TranscriptEffort.normalize(effort) ?? effort.lowercased()
    }

    private var tier: TranscriptEffort.Tier {
        TranscriptEffort.tier(for: normalized)
    }

    private var tint: Color {
        switch tier {
        case .low: return .secondary
        case .medium: return .blue
        case .high: return .indigo
        case .max: return .purple
        }
    }

    private var symbol: String {
        switch tier {
        case .low: return "dial.low"
        case .medium: return "dial.medium"
        case .high: return "dial.high"
        case .max: return "bolt.fill"
        }
    }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .semibold))
            Text(normalized)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.11), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.24)))
        .fixedSize()
        .help(L10n.text("Уровень effort модели: \(normalized)"))
        .accessibilityLabel(L10n.text("Уровень effort модели: \(normalized)"))
        .background {
            if ManualReviewController.active != nil {
                TelemetryReviewProbe(kind: "thinking-effort-badge", text: normalized, value: tier.rawValue)
            }
        }
    }
}

struct TranscriptModelChip: View {
    var model: String

    var body: some View {
        Text(model)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4))
            .help(L10n.text("Модель шага: \(model)"))
    }
}

struct TranscriptSubagentChip: View {
    var origin: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 8, weight: .medium))
            Text(origin)
                .font(.system(size: 10, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.secondary)
        .help(L10n.text("Журнал субагента: \(origin)"))
    }
}

/// At-a-glance summary of a model's thinking step with click-to-drill-down
/// metrics and instant access to the virtualized full-text reader (⌘F).
struct TranscriptThinkingCard: View {
    var event: TranscriptEvent
    var thinking: TranscriptThinking
    var model: String?
    var effort: String?
    var timestamp: String?
    var standalone: Bool
    var query: String
    @Binding var isExpanded: Bool
    var copy: (String) -> Void
    var open: (String, String, Bool) -> Void

    private let tint = Color.indigo

    private var preview: TranscriptTextPreview {
        TranscriptTextPreview(thinking.text)
    }

    private var collapsedSummary: String {
        preview.text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var tokenBadgeText: String? {
        guard let tokens = thinking.tokens, tokens > 0 else { return nil }
        return thinking.tokenSource == .estimated
            ? L10n.text("≈ \(tokens) ток.")
            : L10n.text("\(tokens) ток.")
    }

    private var sharePercent: Int? {
        guard let share = thinking.shareOfOutput else { return nil }
        return Int((share * 100).rounded())
    }

    private var fullReaderText: String {
        var headerLines: [String] = [L10n.text("Размышление")]
        if let model, !model.isEmpty {
            headerLines.append("\(L10n.text("Модель")): \(model)")
        }
        if let effort, !effort.isEmpty {
            headerLines.append("\(L10n.text("Effort")): \(effort)")
        }
        if let tokens = thinking.tokens, tokens > 0 {
            let formatted = thinking.tokenSource == .estimated
                ? L10n.text("≈ \(tokens) (оценка по тексту)")
                : L10n.text("\(tokens) (из журнала)")
            headerLines.append("\(L10n.text("Токены thinking")): \(formatted)")
        }
        if let pct = sharePercent, let tokens = thinking.tokens, let output = thinking.outputTokens {
            headerLines.append("\(L10n.text("Доля в Output")): " + L10n.text("\(pct)% (\(tokens) из \(output))"))
        }
        if let duration = thinking.durationSeconds {
            headerLines.append("\(L10n.text("Время размышления")): \(TranscriptTimingFormat.duration(duration))")
        }
        if let rate = thinking.tokensPerSecond {
            headerLines.append("\(L10n.text("Скорость")): \(TranscriptTimingFormat.rate(rate))")
        }
        let header = headerLines.joined(separator: "\n")
        if thinking.text.isEmpty { return header }
        return header + "\n\n---\n\n" + thinking.text
    }

    var body: some View {
        let corner: CGFloat = standalone ? 10 : 8
        VStack(alignment: .leading, spacing: 0) {
            Button { isExpanded.toggle() } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "brain")
                        .font(.system(size: standalone ? 12 : 11, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: standalone ? 26 : 22, height: standalone ? 26 : 22)
                        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: standalone ? 7 : 6))

                    VStack(alignment: .leading, spacing: 4) {
                        if standalone {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .center, spacing: 7) {
                                    Text(L10n.text("Размышление"))
                                        .font(.system(size: 12, weight: .semibold))
                                        .fixedSize()
                                    if let model, !model.isEmpty { TranscriptModelChip(model: model) }
                                    if let effort, !effort.isEmpty { TranscriptEffortBadge(effort: effort) }
                                    if let origin = event.origin { TranscriptSubagentChip(origin: origin) }
                                    metricsInline
                                    Spacer(minLength: 4)
                                    if let timestamp {
                                        Text(timestamp).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
                                    }
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .center, spacing: 7) {
                                        Text(L10n.text("Размышление"))
                                            .font(.system(size: 12, weight: .semibold))
                                            .fixedSize()
                                        if let model, !model.isEmpty { TranscriptModelChip(model: model) }
                                        if let effort, !effort.isEmpty { TranscriptEffortBadge(effort: effort) }
                                        if let origin = event.origin { TranscriptSubagentChip(origin: origin) }
                                        Spacer(minLength: 4)
                                        if let timestamp {
                                            Text(timestamp).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
                                        }
                                    }
                                    metricsInline
                                }
                            }
                        } else {
                            HStack(alignment: .center, spacing: 7) {
                                Text(L10n.text("Размышление"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .fixedSize()
                                metricsInline
                                Spacer(minLength: 4)
                            }
                        }

                        if !isExpanded {
                            if !collapsedSummary.isEmpty {
                                Text(collapsedSummary)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if thinking.isEncrypted {
                                HStack(spacing: 5) {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 9))
                                    Text(L10n.text("Текст скрыт моделью · записаны метрики"))
                                        .lineLimit(1)
                                }
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10, height: 16)
                }
                .padding(.horizontal, standalone ? 12 : 10)
                .padding(.vertical, standalone ? 10 : 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Размышление"))
            .accessibilityValue(isExpanded ? L10n.text("Развёрнуто") : L10n.text("Свёрнуто"))
            .background {
                if ManualReviewController.active != nil {
                    TelemetryReviewProbe(
                        kind: "thinking-card-toggle",
                        text: event.id,
                        value: isExpanded ? 1 : 0,
                        action: { isExpanded.toggle() }
                    )
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Divider().overlay(tint.opacity(0.12))

                    metricsGrid

                    if !thinking.text.isEmpty {
                        Text(String(thinking.text.prefix(1800)))
                            .font(.system(size: 12))
                            .lineSpacing(3.5)
                            .foregroundStyle(.primary.opacity(0.92))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                    } else if thinking.isEncrypted {
                        Label(
                            L10n.text("Модель вернула зашифрованный или скрытый блок размышления. Полный текст недоступен в журнале, но метрики шага сохранены."),
                            systemImage: "lock.fill"
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 14) {
                        if !thinking.text.isEmpty {
                            Button {
                                open(L10n.text("Размышление"), fullReaderText, false)
                            } label: {
                                Label(L10n.text("Прочитать полностью"), systemImage: "arrow.up.left.and.arrow.down.right")
                            }
                            .background {
                                if ManualReviewController.active != nil {
                                    TelemetryReviewProbe(
                                        kind: "thinking-card-full",
                                        text: event.id,
                                        action: { open(L10n.text("Размышление"), fullReaderText, false) }
                                    )
                                }
                            }
                        }

                        Button {
                            open(L10n.text("Исходная запись"), event.raw, true)
                        } label: {
                            Label("JSON", systemImage: "curlybraces")
                        }
                        .help(L10n.text("Исходная запись"))
                        .accessibilityLabel(L10n.text("Исходная запись"))

                        Spacer(minLength: 0)

                        if !thinking.text.isEmpty {
                            Button { copy(thinking.text) } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .help(L10n.text("Скопировать размышление"))
                            .accessibilityLabel(L10n.text("Скопировать размышление"))
                        }
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.borderless)

                    if !query.isEmpty,
                       !thinking.text.isEmpty,
                       !String(thinking.text.prefix(1800)).localizedCaseInsensitiveContains(query),
                       thinking.text.localizedCaseInsensitiveContains(query) {
                        Button(L10n.text("Совпадение в полном содержимом")) {
                            open(L10n.text("Размышление"), fullReaderText, false)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }
                }
                .padding(.horizontal, standalone ? 12 : 10)
                .padding(.bottom, standalone ? 11 : 9)
            }
        }
        .background(
            standalone ? Color(nsColor: .controlBackgroundColor) : Color.clear,
            in: RoundedRectangle(cornerRadius: corner)
        )
        .background(tint.opacity(standalone ? 0.035 : 0.045), in: RoundedRectangle(cornerRadius: corner))
        .overlay(
            RoundedRectangle(cornerRadius: corner)
                .strokeBorder(tint.opacity(isExpanded ? 0.28 : 0.17))
        )
    }

    @ViewBuilder
    private var metricsInline: some View {
        HStack(spacing: 6) {
            if let tokenBadgeText {
                Text(tokenBadgeText)
                    .fontWeight(.medium)
                    .fixedSize()
            }
            if let share = thinking.shareOfOutput, let pct = sharePercent {
                HStack(spacing: 4) {
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(tint.opacity(0.16))
                            .frame(width: 24, height: 4)
                        Capsule()
                            .fill(tint.opacity(0.78))
                            .frame(width: max(3, min(24, CGFloat(share) * 24)), height: 4)
                    }
                    .accessibilityHidden(true)
                    Text(L10n.text("\(pct)% output"))
                        .fixedSize()
                }
            }
            if let duration = thinking.durationSeconds {
                Text("· " + TranscriptTimingFormat.duration(duration))
                    .fixedSize()
            }
        }
        .font(.system(size: 10.5))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var metricsGrid: some View {
        let columns = [
            GridItem(.adaptive(minimum: 155, maximum: 260), spacing: 10, alignment: .leading)
        ]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            if let model, !model.isEmpty {
                metricCell(title: L10n.text("Модель"), value: model, monospaced: true)
            }
            if let effort, !effort.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("Effort"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TranscriptEffortBadge(effort: effort)
                }
            }
            if let tokens = thinking.tokens, tokens > 0 {
                let value = thinking.tokenSource == .estimated
                    ? L10n.text("≈ \(tokens) (оценка по тексту)")
                    : L10n.text("\(tokens) (из журнала)")
                metricCell(title: L10n.text("Токены thinking"), value: value)
            }
            if let pct = sharePercent, let tokens = thinking.tokens, let output = thinking.outputTokens {
                metricCell(
                    title: L10n.text("Доля в Output"),
                    value: L10n.text("\(pct)% (\(tokens) из \(output))")
                )
            }
            if let duration = thinking.durationSeconds {
                metricCell(
                    title: L10n.text("Время размышления"),
                    value: TranscriptTimingFormat.duration(duration)
                )
            }
            if let rate = thinking.tokensPerSecond {
                metricCell(
                    title: L10n.text("Скорость"),
                    value: TranscriptTimingFormat.rate(rate)
                )
            }
            if !thinking.text.isEmpty {
                metricCell(
                    title: L10n.text("Объём текста"),
                    value: L10n.count(thinking.text.count, .characters)
                )
            }
        }
    }

    private func metricCell(title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: monospaced ? .monospaced : .default))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)
        }
    }
}
