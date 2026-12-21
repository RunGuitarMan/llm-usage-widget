import SwiftUI

private struct TariffDraft: Equatable {
    var input = "0"
    var output = "0"
    var cacheRead = "0"
    var cacheWrite = "0"
    var thoughts = ""

    init(tariff: CustomModelTariff = .free) {
        input = Self.formatRate(tariff.inputPerMillion)
        output = Self.formatRate(tariff.outputPerMillion)
        cacheRead = Self.formatRate(tariff.cacheReadPerMillion)
        cacheWrite = Self.formatRate(tariff.cacheWritePerMillion)
        if let thoughtsVal = tariff.thoughtsPerMillion, thoughtsVal != tariff.outputPerMillion {
            thoughts = Self.formatRate(thoughtsVal)
        } else {
            thoughts = ""
        }
    }

    static func formatRate(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        let formatter = NumberFormatter()
        formatter.locale = L10n.locale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 4
        formatter.usesGroupingSeparator = false
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    func parse() -> CustomModelTariff? {
        func number(_ raw: String, allowEmpty: Bool = false) -> Double?? {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: ".")
            if cleaned.isEmpty {
                return allowEmpty ? .some(nil) : .some(0)
            }
            guard let parsed = Double(cleaned), parsed.isFinite,
                  parsed >= 0, parsed <= CustomModelTariff.maximumPerMillion else {
                return nil
            }
            return .some(parsed)
        }

        guard let inVal = number(input), let inputRate = inVal,
              let outVal = number(output), let outputRate = outVal,
              let crVal = number(cacheRead), let cacheReadRate = crVal,
              let cwVal = number(cacheWrite), let cacheWriteRate = cwVal,
              let thVal = number(thoughts, allowEmpty: true) else {
            return nil
        }
        let tariff = CustomModelTariff(
            inputPerMillion: inputRate,
            outputPerMillion: outputRate,
            cacheReadPerMillion: cacheReadRate,
            cacheWritePerMillion: cacheWriteRate,
            thoughtsPerMillion: thVal,
            isUserModified: true
        )
        return tariff.isValid ? tariff : nil
    }
}

struct CustomPricingSettingsView: View {
    @ObservedObject var store: UsageStore
    @State private var editingPrefix: String?
    @State private var prefixDraft = TariffDraft()
    @State private var prefixError = false

    @State private var editingModel: String?
    @State private var modelDraft = TariffDraft()
    @State private var modelError = false

    @State private var newTargetName = ""
    @State private var newDraft = TariffDraft()
    @State private var newTargetError: String?
    @State private var confirmResetAll = false

    private var sortedPrefixes: [(prefix: String, tariff: CustomModelTariff, isBuiltIn: Bool)] {
        let effective = store.customPricingPolicy.effectivePrefixes
        return effective.keys.sorted { lhs, rhs in
            if lhs == CustomPricingPolicy.tgptPrefix { return true }
            if rhs == CustomPricingPolicy.tgptPrefix { return false }
            return lhs < rhs
        }.compactMap { key in
            guard let tariff = effective[key] else { return nil }
            return (key, tariff, CustomPricingPolicy.builtInPrefixDefaults[key] != nil)
        }
    }

    private var nonTGPTModelOverrides: [(model: String, tariff: CustomModelTariff)] {
        store.customPricingPolicy.effectiveModelOverrides
            .filter { !CustomPricingPolicy.isTGPTModel($0.key) }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    var body: some View {
        Form {
            Section(L10n.text("Правила по префиксу")) {
                Text(L10n.text("Тарифы задаются в USD за 1 млн токенов ($ / 1M). Все модели tgpt* по умолчанию считаются бесплатными ($0). Модели других агентов (Claude, Codex, Gemini и др.) продолжают рассчитываться по стандартным тарифам ccusage, если не переопределены ниже."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(sortedPrefixes, id: \.prefix) { item in
                    prefixRow(item.prefix, tariff: item.tariff, isBuiltIn: item.isBuiltIn)
                }
            }

            Section(L10n.text("Модели tgpt")) {
                Text(L10n.text("Предзаполнены модели Nessy и найденные в журналах модели tgpt. По умолчанию наследуют правило tgpt* ($0), но для любой модели можно задать отдельную цену."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(store.knownTGPTModels, id: \.self) { model in
                    tgptModelRow(model)
                }
            }

            if !nonTGPTModelOverrides.isEmpty {
                Section(L10n.text("Переопределённые модели других провайдеров")) {
                    ForEach(nonTGPTModelOverrides, id: \.model) { item in
                        customModelRow(item.model, tariff: item.tariff)
                    }
                }
            }

            Section(L10n.text("Добавить или переопределить тариф")) {
                HStack(spacing: 8) {
                    TextField(L10n.text("Имя модели или префикс* (например, tgpt/my-model)"), text: $newTargetName)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("custom-pricing-target")
                    let candidates = store.knownModels
                    if !candidates.isEmpty {
                        Menu(L10n.text("Из найденных")) {
                            ForEach(candidates, id: \.self) { candidate in
                                Button(candidate) { newTargetName = candidate }
                            }
                        }
                        .fixedSize()
                    }
                }

                tariffFields(draft: $newDraft)

                if let newTargetError {
                    Text(newTargetError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Button(L10n.text("Сохранить тариф"), action: addNewTariff)
                        .disabled(newTargetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("custom-pricing-save")
                    Spacer()
                    if store.customPricingPolicy.hasExplicitOverrides {
                        Button(L10n.text("Сбросить все изменения…"), role: .destructive) {
                            confirmResetAll = true
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("custom-pricing-form")
        .task {
            await store.refreshDiscoveredModels()
        }
        .alert(L10n.text("Сбросить пользовательские тарифы?"), isPresented: $confirmResetAll) {
            Button(L10n.text("Сбросить"), role: .destructive) {
                editingPrefix = nil
                editingModel = nil
                store.resetAllCustomPricing()
                triggerRecalculation()
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("Все модели tgpt вернутся к тарифу $0 по умолчанию, а остальные модели — к стандартным ценам ccusage."))
        }
    }

    @ViewBuilder
    private func prefixRow(_ prefix: String, tariff: CustomModelTariff, isBuiltIn: Bool) -> some View {
        let isEditing = editingPrefix == prefix
        let isUserModified = store.customPricingPolicy.prefixOverrides[prefix] != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ProviderLogo(provider: prefix == CustomPricingPolicy.tgptPrefix ? .tbank : .custom)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("\(prefix)*")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        Text(isUserModified ? L10n.text("Изменено") : L10n.text("По умолчанию"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                    Text(prefix == CustomPricingPolicy.tgptPrefix
                         ? L10n.text("Все текущие и новые модели tgpt (Nessy, Т-Банк)")
                         : L10n.text("Все модели с префиксом \(prefix)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(summaryText(for: tariff))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(tariff.isZero ? .secondary : .primary)
                if isUserModified {
                    Button(L10n.text("Сбросить")) {
                        if editingPrefix == prefix { editingPrefix = nil }
                        store.resetCustomPrefixTariff(for: prefix)
                        triggerRecalculation()
                    }
                    .controlSize(.small)
                } else if !isBuiltIn {
                    Button(L10n.text("Удалить")) {
                        if editingPrefix == prefix { editingPrefix = nil }
                        store.removeCustomPrefixTariff(for: prefix)
                        triggerRecalculation()
                    }
                    .controlSize(.small)
                }
                Button(isEditing ? L10n.text("Готово") : L10n.text("Изменить")) {
                    if isEditing {
                        editingPrefix = nil
                        prefixError = false
                    } else {
                        editingModel = nil
                        prefixDraft = TariffDraft(tariff: tariff)
                        prefixError = false
                        editingPrefix = prefix
                    }
                }
                .controlSize(.small)
            }

            if isEditing {
                Divider()
                tariffFields(draft: $prefixDraft)
                if prefixError {
                    Text(L10n.text("Введите неотрицательные числа в USD за 1 млн токенов."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Button(L10n.text("Применить")) {
                        guard let parsed = prefixDraft.parse(),
                              store.setCustomPrefixTariff(parsed, for: prefix) else {
                            prefixError = true
                            return
                        }
                        prefixError = false
                        editingPrefix = nil
                        triggerRecalculation()
                    }
                    Button(L10n.text("Cancel")) {
                        editingPrefix = nil
                        prefixError = false
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func tgptModelRow(_ model: String) -> some View {
        let direct = store.customPricingPolicy.modelOverrides[model]
        let effective = store.customPricingPolicy.tariff(for: model) ?? .free
        let isEditing = editingModel == model
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ProviderLogo(provider: .tbank)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(direct != nil
                         ? L10n.text("Индивидуальный тариф · \(summaryText(for: effective))")
                         : L10n.text("\(summaryText(for: effective)) · по правилу tgpt*"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if direct != nil {
                    Button(L10n.text("Сбросить")) {
                        if editingModel == model { editingModel = nil }
                        store.removeCustomModelTariff(for: model)
                        triggerRecalculation()
                    }
                    .controlSize(.small)
                }
                Button(isEditing ? L10n.text("Готово") : L10n.text("Изменить")) {
                    if isEditing {
                        editingModel = nil
                        modelError = false
                    } else {
                        editingPrefix = nil
                        modelDraft = TariffDraft(tariff: effective)
                        modelError = false
                        editingModel = model
                    }
                }
                .controlSize(.small)
            }

            if isEditing {
                Divider()
                tariffFields(draft: $modelDraft)
                if modelError {
                    Text(L10n.text("Введите неотрицательные числа в USD за 1 млн токенов."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Button(L10n.text("Применить")) {
                        guard let parsed = modelDraft.parse(),
                              store.setCustomModelTariff(parsed, for: model) else {
                            modelError = true
                            return
                        }
                        modelError = false
                        editingModel = nil
                        triggerRecalculation()
                    }
                    Button(L10n.text("Cancel")) {
                        editingModel = nil
                        modelError = false
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func customModelRow(_ model: String, tariff: CustomModelTariff) -> some View {
        let isEditing = editingModel == model
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ProviderLogos(models: [model])
                VStack(alignment: .leading, spacing: 3) {
                    Text(model)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(summaryText(for: tariff))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(L10n.text("Удалить")) {
                    if editingModel == model { editingModel = nil }
                    store.removeCustomModelTariff(for: model)
                    triggerRecalculation()
                }
                .controlSize(.small)
                Button(isEditing ? L10n.text("Готово") : L10n.text("Изменить")) {
                    if isEditing {
                        editingModel = nil
                        modelError = false
                    } else {
                        editingPrefix = nil
                        modelDraft = TariffDraft(tariff: tariff)
                        modelError = false
                        editingModel = model
                    }
                }
                .controlSize(.small)
            }

            if isEditing {
                Divider()
                tariffFields(draft: $modelDraft)
                if modelError {
                    Text(L10n.text("Введите неотрицательные числа в USD за 1 млн токенов."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Button(L10n.text("Применить")) {
                        guard let parsed = modelDraft.parse(),
                              store.setCustomModelTariff(parsed, for: model) else {
                            modelError = true
                            return
                        }
                        modelError = false
                        editingModel = nil
                        triggerRecalculation()
                    }
                    Button(L10n.text("Cancel")) {
                        editingModel = nil
                        modelError = false
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func tariffFields(draft: Binding<TariffDraft>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    rateField(title: "Input", placeholder: "0", text: draft.input)
                    rateField(title: "Output", placeholder: "0", text: draft.output)
                    rateField(title: "Cache read", placeholder: "0", text: draft.cacheRead)
                    rateField(title: "Cache create", placeholder: "0", text: draft.cacheWrite)
                    rateField(title: "Thoughts", placeholder: L10n.text("= Output"), text: draft.thoughts)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        rateField(title: "Input", placeholder: "0", text: draft.input)
                        rateField(title: "Output", placeholder: "0", text: draft.output)
                        rateField(title: "Thoughts", placeholder: L10n.text("= Output"), text: draft.thoughts)
                    }
                    HStack(spacing: 10) {
                        rateField(title: "Cache read", placeholder: "0", text: draft.cacheRead)
                        rateField(title: "Cache create", placeholder: "0", text: draft.cacheWrite)
                    }
                }
            }
            Text(L10n.text("Ставки в USD за 1 000 000 токенов ($ / 1M). Если поле Thoughts пустое, используется ставка Output."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func rateField(title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(minWidth: 72)
        }
    }

    private func summaryText(for tariff: CustomModelTariff) -> String {
        if tariff.isZero {
            return L10n.text("$0 / 1M · бесплатно")
        }
        let inStr = TariffDraft.formatRate(tariff.inputPerMillion)
        let outStr = TariffDraft.formatRate(tariff.outputPerMillion)
        let crStr = TariffDraft.formatRate(tariff.cacheReadPerMillion)
        return L10n.text("In $\(inStr) · Out $\(outStr) · Cache $\(crStr) / 1M")
    }

    private func addNewTariff() {
        newTargetError = nil
        let trimmed = newTargetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let parsed = newDraft.parse() else {
            newTargetError = L10n.text("Введите неотрицательные числа в USD за 1 млн токенов.")
            return
        }
        let isPrefix = trimmed.hasSuffix("*")
        let ok: Bool
        if isPrefix {
            ok = store.setCustomPrefixTariff(parsed, for: trimmed)
        } else {
            ok = store.setCustomModelTariff(parsed, for: trimmed)
        }
        guard ok else {
            newTargetError = L10n.text("Проверьте имя модели или префикса.")
            return
        }
        newTargetName = ""
        newDraft = TariffDraft()
        triggerRecalculation()
    }

    private func triggerRecalculation() {
        guard !store.isDemo else { return }
        Task { await store.selectPeriod() }
    }
}
