import AppKit
import SwiftUI

@MainActor enum WindowChecks {
    static func run(_ review: ManualReviewController) async throws {
        guard let window = review.dashboard else { try ReviewCheck.require(false, "Missing production dashboard"); return }
        let store = review.store
        for provider in ModelProvider.brandedCases {
            try ReviewCheck.require(ProviderLogo.images[provider]?.isValid == true, "Missing bundled provider logo: \(provider)")
        }
        for language in [InterfaceLanguage.english, .russian] {
            review.language = language
            review.changePresentation()
            try await ReviewCheck.select("overview", in: review)
            guard let host = window.contentView, let sidebar = ReviewCheck.sidebar(in: host) else {
                try ReviewCheck.require(false, "Missing production sidebar"); return
            }
            let normal = window.contentMinSize.width
            try ReviewCheck.require(normal >= 860 && normal < 1160, "Dashboard lost normal minimum width")
            for tab in [DashboardTab.overview, .models, .settings] {
                store.tab = tab
                for width: CGFloat in [1080, 860, 1000, 860] {
                    try await ReviewCheck.resize(window, width: width)
                    try ReviewCheck.toolbar(review)
                    try ReviewCheck.require(sidebar.selectionHighlightStyle == .none, "Native accent fill returned")
                }
                let expected = [DashboardTab.overview, .models].firstIndex(of: tab) ?? -1
                try ReviewCheck.require(sidebar.selectedRow == expected, "Sidebar selection does not follow tab")
            }
            store.tab = .overview
            try await ReviewCheck.settle()
            func arrow(_ key: UInt16, _ characters: String) async throws {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                            isARepeat: false, keyCode: key)!
                sidebar.keyDown(with: event)
                try await ReviewCheck.settle()
            }
            try await arrow(125, "\u{F701}")
            try ReviewCheck.require(store.tab == .models, "Down arrow no longer selects Models")
            try await arrow(126, "\u{F700}")
            try ReviewCheck.require(store.tab == .overview, "Up arrow no longer selects Statistics")
            sidebar.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            try await ReviewCheck.settle()
            try ReviewCheck.require(store.tab == .models, "Native row selection no longer opens Models")
            for _ in 0..<3 {
                for period in [DataPeriod.custom, .yesterday, .today] {
                    store.period = period
                    for tab in [DashboardTab.settings, .overview, .models] {
                        store.tab = tab
                        try await ReviewCheck.settle()
                        try await ReviewCheck.waitForToolbar(review)
                    }
                }
            }
            print("PASS Production toolbar stays unique and trailing; sidebar selection/keyboard navigation in \(language.rawValue)")
            store.tab = .settings
            store.settingsTab = .pricing
            try await ReviewCheck.settle()
            for width: CGFloat in [860, 1080] {
                try await ReviewCheck.resize(window, width: width)
                try ReviewCheck.toolbar(review)
            }
            let baselineNonNessyCost = store.snapshot?.sessions.filter { $0.sourceID != "nessy" }.reduce(0.0) { $0 + $1.usage.cost } ?? 0
            try ReviewCheck.require(
                CustomPricingPolicy.presetTGPTModels.allSatisfy { store.knownTGPTModels.contains($0) },
                "Custom pricing tab lost preset TGPT models: \(store.knownTGPTModels)"
            )
            store.setCustomPrefixTariff(
                CustomModelTariff(inputPerMillion: 2.0, outputPerMillion: 10.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 0, thoughtsPerMillion: 10.0, isUserModified: true),
                for: "tgpt"
            )
            try await ReviewCheck.wait("Custom tgpt* tariff did not recalculate Nessy session cost") {
                (store.snapshot?.sessions.first(where: { $0.sourceID == "nessy" })?.usage.cost ?? 0) > 0.3
            }
            let nonNessyAfterOverride = store.snapshot?.sessions.filter { $0.sourceID != "nessy" }.reduce(0.0) { $0 + $1.usage.cost } ?? 0
            try ReviewCheck.require(
                abs(nonNessyAfterOverride - baselineNonNessyCost) < 1e-9,
                "Custom tgpt* tariff altered non-tgpt agent costs: \(baselineNonNessyCost) -> \(nonNessyAfterOverride)"
            )
            store.resetCustomPrefixTariff(for: "tgpt")
            try await ReviewCheck.wait("Resetting tgpt* tariff did not restore $0 Nessy cost") {
                store.snapshot?.sessions.first(where: { $0.sourceID == "nessy" })?.usage.cost == 0
            }
            store.settingsTab = .general
            try await ReviewCheck.settle()
            try await ReviewCheck.select("source-nessy", in: review)
            try ReviewCheck.require(
                store.sourceFilter == "nessy"
                    && store.displaySnapshot?.sessions.count == 1
                    && store.displaySnapshot?.totals.cost == 0
                    && store.displaySnapshot?.totals.costIsIncomplete != true,
                "Nessy source filter did not display $0 complete cost"
            )
            try await ReviewCheck.select("overview", in: review)
            store.sessionList.setExpanded(false)
            try await ReviewCheck.settle()
            let compactScrolls = Set(ReviewCheck.views(NSScrollView.self, in: host)
                .filter { !$0.isHiddenOrHasHiddenAncestor }.map(ObjectIdentifier.init))
            try ReviewCheck.require(compactScrolls.count == 2, "Statistics should scroll only sidebar and main content")
            for expanded in [true, false, true] {
                store.sessionList.setExpanded(expanded)
                try await ReviewCheck.settle()
                try ReviewCheck.require(compactScrolls == Set(ReviewCheck.views(NSScrollView.self, in: host)
                    .filter { !$0.isHiddenOrHasHiddenAncestor }.map(ObjectIdentifier.init)),
                                        "Session expansion recreated or added a scroll view")
            }
            for width: CGFloat in [860, 1080] { try await ReviewCheck.resize(window, width: width) }
            try ReviewCheck.require(ReviewCheck.views(NSSearchField.self, in: host).first?.isEnabled == true,
                                    "Expanded Statistics lost its search field")
            store.sessionList.setExpanded(false)
            try await ReviewCheck.settle()
            try ReviewCheck.require(ReviewCheck.views(NSSearchField.self, in: host).first?.isEnabled == false,
                                    "Collapsed search can accept hidden input")
            store.sessionList.setExpanded(true)
            store.selectedSessionID = store.snapshot!.sessions[0].id
            try await ReviewCheck.wait("Inspector did not reserve its minimum width") { window.contentMinSize.width >= 1160 }
            try await ReviewCheck.resize(window, width: 1160)
            store.selectedSessionID = nil
            try await ReviewCheck.wait("Closing inspector did not release its minimum width") {
                window.contentMinSize.width == normal && DashboardWindowCoordinator.isInspectorCollapsed(in: window)
            }
            try await ReviewCheck.resize(window, width: 860)
            try WindowChromeChecks.verifySidebarRadius(window, "WindowChecks (\(language.rawValue))")
            try ReviewCheck.require(review.dashboard === window, "Checks replaced the production window")
            print("PASS Production viewport/search/inspector/Nessy/pricing geometry in \(language.rawValue)")

            for scenario in ["chat-normal", "chat-nessy", "chat-expensive", "chat-analytics", "chat-tools", "chat-errors"] {
                try await ReviewCheck.select(scenario, in: review)
                guard let sheet = window.attachedSheet else { try ReviewCheck.require(false, "Chat bypassed production sheet"); return }
                for width: CGFloat in [680, 900, 680] {
                    try await ReviewCheck.resize(sheet, width: width, height: 640)
                    try ReviewCheck.require(sheet.contentMinSize.width <= 681, "Chat minimum width grew")
                    if let sheetHost = sheet.contentView {
                        let segmented = ReviewCheck.views(NSSegmentedControl.self, in: sheetHost)
                            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 && $0.bounds.height > 0 }
                        try ReviewCheck.require(!segmented.isEmpty, "Chat header lost segmented controls in \(scenario)")
                        let frames = segmented.map { $0.convert($0.bounds, to: sheetHost) }
                        for (idx, control) in segmented.enumerated() {
                            let rect = frames[idx]
                            try ReviewCheck.require(
                                rect.minX >= 18 && rect.maxX <= sheetHost.bounds.width - 18,
                                "Segmented control escaped chat margins in \(scenario) (\(language.rawValue), \(Int(width))px): \(rect) in \(sheetHost.bounds.width)"
                            )
                            try ReviewCheck.require(
                                control.bounds.width + 1 >= control.fittingSize.width,
                                "Segmented control clipped below intrinsic width in \(scenario) (\(language.rawValue), \(Int(width))px): \(control.bounds.width) < \(control.fittingSize.width)"
                            )
                            for otherIdx in (idx + 1)..<frames.count {
                                try ReviewCheck.require(
                                    !rect.insetBy(dx: 0.5, dy: 0.5).intersects(frames[otherIdx].insetBy(dx: 0.5, dy: 0.5)),
                                    "Segmented controls overlap in \(scenario) (\(language.rawValue), \(Int(width))px): \(rect) vs \(frames[otherIdx])"
                                )
                            }
                        }
                        if scenario == "chat-normal" {
                            try await ReviewCheck.wait("Missing thinking cards in \(scenario)") {
                                let toggles = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                    .filter { $0.kind == "thinking-card-toggle" && !$0.isHiddenOrHasHiddenAncestor }
                                let efforts = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                    .filter { $0.kind == "thinking-effort-badge" && !$0.isHiddenOrHasHiddenAncestor }
                                return !toggles.isEmpty && !efforts.isEmpty
                            }
                            let toggles = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                .filter { $0.kind == "thinking-card-toggle" && !$0.isHiddenOrHasHiddenAncestor }
                            let efforts = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                .filter { $0.kind == "thinking-effort-badge" && !$0.isHiddenOrHasHiddenAncestor }
                            for probe in toggles + efforts {
                                let rect = probe.convert(probe.bounds, to: sheetHost)
                                try ReviewCheck.require(
                                    rect.minX >= 0 && rect.maxX <= sheetHost.bounds.width + 1,
                                    "Thinking/effort view escaped \(Int(width))px sheet in \(scenario): \(rect) in \(sheetHost.bounds.width)"
                                )
                            }
                        }
                    }
                }
                if scenario == "chat-normal", let sheetHost = sheet.contentView {
                    let toggles = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                        .filter { $0.kind == "thinking-card-toggle" && !$0.isHiddenOrHasHiddenAncestor }
                    try ReviewCheck.require(toggles.allSatisfy { $0.value == 0 }, "Thinking cards did not start collapsed in chat-normal")
                    let targetToggle = toggles.first(where: { $0.text == "2" }) ?? toggles[0]
                    let targetID = targetToggle.text
                    targetToggle.action?()
                    try await ReviewCheck.wait("Thinking card did not expand on click") {
                        ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                            .contains { $0.kind == "thinking-card-toggle" && $0.text == targetID && $0.value == 1 }
                            && ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                .contains { $0.kind == "thinking-card-full" && $0.text == targetID && !$0.isHiddenOrHasHiddenAncestor }
                    }
                    let fullProbe = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                        .first { $0.kind == "thinking-card-full" && $0.text == targetID && !$0.isHiddenOrHasHiddenAncestor }
                    fullProbe?.action?()
                    try await ReviewCheck.wait("Thinking full reader sheet did not open") {
                        guard let readerHost = sheet.attachedSheet?.contentView,
                              let textView = ReviewCheck.views(NSTextView.self, in: readerHost).first else { return false }
                        return textView.string.contains("SessionsView") && (targetID != "2" || textView.string.contains("380"))
                    }
                        if let readerSheet = sheet.attachedSheet,
                           let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: readerSheet.windowNumber, context: nil, characters: "\u{1b}",
                                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                            readerSheet.makeKeyAndOrderFront(nil)
                            _ = readerSheet.performKeyEquivalent(with: esc)
                            try await ReviewCheck.wait("Thinking full reader sheet did not close") { sheet.attachedSheet == nil }
                        }
                    }
                    if scenario == "chat-analytics", let sheetHost = sheet.contentView {
                        try await ReviewCheck.wait("Missing tool waste overview card in chat-analytics") {
                            ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                .contains { $0.kind == "tool-waste-overview" && $0.value >= 2 && !$0.isHiddenOrHasHiddenAncestor }
                        }
                        if let overview = ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                            .first(where: { $0.kind == "tool-waste-overview" && !$0.isHiddenOrHasHiddenAncestor }) {
                            let rect = overview.convert(overview.bounds, to: sheetHost)
                            try ReviewCheck.require(
                                rect.minX >= 0 && rect.maxX <= sheetHost.bounds.width + 1,
                                "Tool waste overview escaped \(Int(sheetHost.bounds.width))px sheet: \(rect)"
                            )
                            overview.action?()
                            try await ReviewCheck.wait("Tool waste issues mode did not render flagged tool badges") {
                                ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                    .contains { $0.kind == "tool-issue-badge" && !$0.isHiddenOrHasHiddenAncestor }
                            }
                            for badge in ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                .filter({ $0.kind == "tool-issue-badge" && !$0.isHiddenOrHasHiddenAncestor }) {
                                let bRect = badge.convert(badge.bounds, to: sheetHost)
                                try ReviewCheck.require(
                                    bRect.minX >= 0 && bRect.maxX <= sheetHost.bounds.width + 1,
                                    "Tool issue badge escaped sheet bounds: \(bRect)"
                                )
                            }
                            overview.action?()
                            try await ReviewCheck.wait("Tool waste overview did not switch back to all tools") {
                                ReviewCheck.views(TelemetryReviewProbe.Probe.self, in: sheetHost)
                                    .contains { $0.kind == "tool-waste-overview" && $0.text == "all" }
                            }
                        }
                    }
                }
            print("PASS Production chat/analytics/tools/error sheets fit 680/900px in \(language.rawValue)")
        }
        try await ReviewCheck.select("overview", in: review)
        try await ComponentChecks.run(store: store)
    }

    static func sidebarAppearance(_ review: ManualReviewController) async throws {
        let window = review.dashboard!
        try await ReviewCheck.wait("Catalogue scene did not open") { review.panel != nil }
        // The preceding scenario dismisses a real sheet asynchronously. Its final
        // focus restoration must complete before this check switches windows.
        print("REVIEW Sidebar: waiting for the preceding sheet to close")
        try await ReviewCheck.wait("Chat sheet did not finish closing before sidebar focus check") {
            window.attachedSheet == nil
        }
        NSApp.activate(ignoringOtherApps: true)
        // Check both themes before resigning application focus. This is the final
        // UI check: accessory apps cannot reliably steal activation back after
        // voluntarily deactivating. No environment value or row state is overridden.
        for active in [true, false] {
            if active { review.showDashboard() }
            else { NSApp.deactivate() }
            for appearance in [ReviewAppearance.light, .dark] {
                review.appearance = appearance
                review.changePresentation()
                print("REVIEW Sidebar: switching \(appearance), active=\(active)")
                var accentPixels = -1
                var neutralFill = false
                do {
                    // A key-window notification precedes SwiftUI's appearance update.
                    // Wait for the actual rendered state, not an arbitrary 200ms delay.
                    try await ReviewCheck.wait("Sidebar appearance did not settle") {
                        let focused = active ? (NSApp.isActive && window.isKeyWindow)
                            : (!window.isKeyWindow && !window.isMainWindow)
                        // Do not trigger an offscreen draw before the live SwiftUI
                        // view has consumed the native focus notification.
                        guard focused, review.observedSidebarAppearance[DashboardTab.overview.symbol] == active,
                              window.attachedSheet == nil,
                              let host = window.contentView, let table = ReviewCheck.sidebar(in: host),
                              table.selectedRow >= 0,
                              let row = table.rowView(atRow: table.selectedRow, makeIfNecessary: true),
                              let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds) else { return false }
                        row.cacheDisplay(in: row.bounds, to: bitmap)
                        accentPixels = 0
                        for y in 0..<bitmap.pixelsHigh {
                            for x in 0..<bitmap.pixelsWide {
                                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.3 else { continue }
                                let c = [color.redComponent, color.greenComponent, color.blueComponent]
                                if c.max()! - c.min()! > 0.15 { accentPixels += 1 }
                            }
                        }
                        guard bitmap.pixelsWide > 28,
                              let fill = bitmap.colorAt(x: bitmap.pixelsWide - 28, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB) else { return false }
                        let c = [fill.redComponent, fill.greenComponent, fill.blueComponent]
                        neutralFill = fill.alphaComponent > 0.01 && c.max()! - c.min()! < 0.03
                        return (active ? accentPixels > 10 : accentPixels == 0) && neutralFill
                    }
                } catch {
                    if let host = window.contentView, let table = ReviewCheck.sidebar(in: host),
                       let row = table.rowView(atRow: table.selectedRow, makeIfNecessary: false) {
                        print("REVIEW Sidebar failure: emphasized=\(row.isEmphasized), tableStyle=\(table.selectionHighlightStyle.rawValue), rowStyle=\(row.selectionHighlightStyle.rawValue), observations=\(review.observedSidebarAppearance)")
                    }
                    try ReviewCheck.require(false, "Sidebar did not follow active state: \(appearance), active=\(active), observed=\(String(describing: review.observedSidebarAppearance[DashboardTab.overview.symbol])), pixels=\(accentPixels), neutralFill=\(neutralFill), key=\(window.isKeyWindow), main=\(window.isMainWindow), appActive=\(NSApp.isActive)")
                }
            }
        }
        print("PASS Production sidebar selection in light/dark and active/inactive states")
    }
}
