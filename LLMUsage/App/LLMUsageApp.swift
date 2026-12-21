import SwiftUI
import AppKit

@MainActor
final class UsageAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let dashboard = DashboardWindowCoordinator()
    let activation = UsageActivation()
    private var menuBarController: MenuBarController?
    private let menuLocalization = AppMenuLocalization()
    private weak var telemetry: ClaudeTelemetryCoordinator?
    private let iconAppearance = AppIconAppearance()

    func applicationDidFinishLaunching(_ notification: Notification) {
        iconAppearance.start(application: .shared)
        if AppLaunchReceipt.requested {
            setbuf(stdout, nil)
            print("APP Application did finish launching")
        }
        if ManualReviewController.active == nil && !CommandLine.arguments.contains("--demo") {
            Task { await WidgetExtensionLifecycle.reconcile() }
        }
    }

    func installMenuBar(store: UsageStore, openRoute: @escaping (UsageRoute) -> Void) {
        iconAppearance.start(application: .shared)
        guard menuBarController == nil else { return }
        telemetry = store.telemetry
        menuBarController = MenuBarController(store: store, openRoute: openRoute)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let telemetry else { return .terminateNow }
        Task { await telemetry.shutdown(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { activation.open(url) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        telemetry?.stopImmediately()
        menuBarController?.tearDown()
        ManualReviewController.active?.cleanup()
    }

    func showMenuBarUsage() { menuBarController?.showPopover() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { activation.present() }
        return true
    }
}

@main
struct LLMUsageApp: App {
    @NSApplicationDelegateAdaptor(UsageAppDelegate.self) private var appDelegate
    @StateObject private var store = makeStore()

    private static func makeStore() -> UsageStore {
        if let review = ManualReviewController.active { return review.store }
        return UsageStore(demo: ProcessInfo.processInfo.arguments.contains("--demo")
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    }

    init() {
        if AppLaunchReceipt.requested { fputs("APP Scene initialized\n", stderr) }
    }

    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("LLM Usage", id: "dashboard") {
            AppRootView(store: store, appDelegate: appDelegate)
                .windowFullScreenBehavior(.enabled)
        }
        .defaultSize(width: 1080, height: 760)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        // The dashboard is a primary window even though the app lives in the menu bar.
        .windowManagerRole(.principal)
        .commands {
            CommandGroup(replacing: .appSettings) {
                OpenUsageButton(store: store, dashboard: appDelegate.dashboard, route: .settings, title: L10n.text("Настройки…")).keyboardShortcut(",")
            }
            CommandGroup(after: .appSettings) {
                Button(L10n.text("Проверить обновления…")) { AppUpdateCoordinator.shared.check() }
                    .disabled(store.isDemo || store.isManualReview)
            }
            CommandGroup(after: .appSettings) {
                if ManualReviewController.active != nil {
                    Button("Каталог проверки UI") { openWindow(id: "manual-review") }.keyboardShortcut("1")
                }
            }
            CommandGroup(after: .windowArrangement) {
                OpenUsageButton(store: store, dashboard: appDelegate.dashboard, route: .overview, title: L10n.text("Открыть обзор"))
                Button(L10n.text("Показать статистику в строке меню")) { appDelegate.showMenuBarUsage() }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
            }
        }
        Window("Каталог проверки — LLM Usage", id: "manual-review") {
            if let review = ManualReviewController.active { ManualReviewPanel(review: review) }
        }
        .defaultSize(width: 500, height: 720)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Window("Содержимое виджетов — LLM Usage", id: "review-widgets") {
            if let review = ManualReviewController.active { ReviewWidgetsView(review: review, store: store) }
        }
        .defaultSize(width: 960, height: 760)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}

struct AppRootView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject private var updates = AppUpdateCoordinator.shared
    var appDelegate: UsageAppDelegate
    @Environment(\.openWindow) private var openWindow

    private enum RootSheet: Identifiable {
        case problem(UsageProblemReference), maintenance
        var id: String {
            switch self { case .problem(let reference): return reference.id; case .maintenance: return "maintenance" }
        }
    }
    private var rootSheet: Binding<RootSheet?> {
        Binding(get: {
            if let reference = store.presentedProblem { return .problem(reference) }
            return updates.presentsSetup ? .maintenance : nil
        }, set: { value in
            guard value == nil else { return }
            if store.presentedProblem != nil { store.presentedProblem = nil }
            else { updates.presentsSetup = false }
        })
    }

    var body: some View {
        DashboardView(store: store, dashboardWindow: appDelegate.dashboard)
            .modifier(ClaudeTelemetryPresentation(store: store, maintenancePresented: rootSheet.wrappedValue != nil))
            .sheet(item: rootSheet) { sheet in
                Group {
                    switch sheet {
                    case .problem(let reference): UsageProblemsView(store: store, requested: reference)
                    case .maintenance: AppMaintenanceSetup(updates: updates)
                    }
                }
                .id(store.interfaceLanguage)
            }
            .environment(\.usageLanguage, store.interfaceLanguage)
            .environment(\.locale, store.interfaceLanguage.locale)
            .background { DashboardWindowConnection(coordinator: appDelegate.dashboard) }
            .task {
                appDelegate.activation.install { [store, openWindow] route in
                    if let route { store.navigate(route) }
                    appDelegate.dashboard.show { openWindow(id: "dashboard") }
                }
                appDelegate.installMenuBar(store: store) { [store, openWindow] route in
                    store.navigate(route)
                    appDelegate.dashboard.show { openWindow(id: "dashboard") }
                }
                await store.telemetry.start()
                if store.isDemo || store.isManualReview { store.start() }
                else {
                    updates.start(store: store) {
                        store.navigate(.settings)
                        appDelegate.dashboard.show { openWindow(id: "dashboard") }
                    }
                }
                if let review = ManualReviewController.active {
                    review.appDelegate = appDelegate
                    print("REVIEW Production root appeared; windows: \(NSApp.windows.map { $0.identifier?.rawValue ?? $0.title })")
                    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "dashboard" }) {
                        review.connect(window: window, openWindow: { openWindow(id: $0) },
                                       showDashboard: { appDelegate.dashboard.show { openWindow(id: "dashboard") } },
                                       showMenu: { appDelegate.showMenuBarUsage() })
                    }
                }
            }
            .environment(\.transcriptServices, ManualReviewController.active?.transcriptServices ?? .live)
            .background {
                if let review = ManualReviewController.active {
                    ReviewWindowConnection { window in
                        review.connect(window: window, openWindow: { openWindow(id: $0) },
                                       showDashboard: { appDelegate.dashboard.show { openWindow(id: "dashboard") } },
                                       showMenu: { appDelegate.showMenuBarUsage() })
                    }
                }
            }
            .onChange(of: store.interfaceLanguage) { _, language in
                ManualReviewController.active?.language = language
                DispatchQueue.main.async { AppMenuLocalization.update() }
            }
            .onAppear { DispatchQueue.main.async { AppMenuLocalization.update() } }
            // URLs are handled by the application delegate even while this
            // menu-bar app's only window is hidden or has not appeared yet.
    }
}

struct OpenUsageButton: View {
    @ObservedObject var store: UsageStore
    var dashboard: DashboardWindowCoordinator
    var route: UsageRoute
    var title: String
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(title) {
            store.navigate(route)
            dashboard.show { openWindow(id: "dashboard") }
        }
    }
}
