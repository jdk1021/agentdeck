import SwiftUI
import AppKit
import ServiceManagement
import UserNotifications
import AgentDeckCore

@main
struct AgentDeckApp: App {
    @NSApplicationDelegateAdaptor(DeckAppDelegate.self) private var appDelegate
    @StateObject private var model = DeckModel()
    var body: some Scene {
        MenuBarExtra {
            MenuPanel().environmentObject(model)
        } label: {
            MenuBarLabel().environmentObject(model)
        }.menuBarExtraStyle(.window)
        Window("AgentDeck", id: "dashboard") {
            Dashboard().environmentObject(model)
        }.defaultSize(width: 840, height: 540)
        // Demo/screenshot aid: the menu bar panel's content in an ordinary window.
        Window("AgentDeck Panel", id: "panel-preview") {
            MenuPanel().environmentObject(model).background(Deck.background)
        }.windowResizability(.contentSize)
        Settings {
            SettingsPanel().environmentObject(model)
        }
        .commands { CommandGroup(after: .newItem) {
            Button("Refresh Usage") { model.refresh(force: true, limits: true) }.keyboardShortcut("r")
        } }
    }
}

final class DeckAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !DemoData.enabled, !CommandLine.arguments.contains("--open-dashboard") else { return }
        for window in NSApp.windows where window.title == "AgentDeck" || window.title == "AgentDeck Panel" {
            window.close()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }
    func applicationShouldRestoreSecureApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldSaveSecureApplicationState(_ app: NSApplication) -> Bool { false }
}

struct MenuBarLabel: View {
    @EnvironmentObject var model: DeckModel
    @Environment(\.openWindow) var openWindow
    @Environment(\.openSettings) var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var handledLaunch = false
    var body: some View {
        Image(nsImage: AgentDeckMark.menuImage(usage: model.menuUsageLevel, dark: colorScheme == .dark,
                                              stale: model.menuStatus == .stale))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("AgentDeck, \(model.menuStatusDescription)")
        .help(model.menuStatusDescription)
        .onAppear {
            guard !handledLaunch else { return }
            handledLaunch = true
            // Demo mode is for screenshots and UI checks: show the windows straight away.
            if let style = DemoData.option("--demo-appearance") { NSApp.appearance = NSAppearance(named: style == "dark" ? .darkAqua : .aqua) }
            if model.demo && CommandLine.arguments.contains("--panel-preview") {
                openWindow(id: "panel-preview")
            } else if model.demo && CommandLine.arguments.contains("--demo-settings") {
                openSettings()
            } else if model.demo || CommandLine.arguments.contains("--open-dashboard") {
                openWindow(id: "dashboard")
            }
            if model.demo || CommandLine.arguments.contains("--open-dashboard") { NSApp.activate(ignoringOtherApps: true) }
        }
    }
}

@MainActor
final class DeckModel: ObservableObject {
    @Published var providers: [Provider] = []
    @Published var records: [UsageRecord] = []
    @Published var registries: [String: AccountRegistry] = [:]
    @Published var settings = DeckSettings()
    @Published var refreshing = false
    @Published var error: String?
    @Published var lastRefresh: Date?
    @Published var eventText = ""
    @Published var aggregated: [JSONValue] = []
    @Published var selection: String?
    private(set) var store: DiskStore?
    private(set) var runtime: CollectorRuntime?
    private(set) var service: CollectorService?
    private(set) var accounts: AccountManager?
    private var timer: Task<Void, Never>?
    private var claudeRecoveryTask: Task<Void, Never>?
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var keyObserver: NSObjectProtocol?
    private var pending = [UsageRequest]()
    private let accountQueue = DispatchQueue(label: "AgentDeck.accounts", qos: .userInitiated)
    private var lastFull = Date.distantPast
    let demo = DemoData.enabled
    init() {
        do {
            let runtime = try CollectorRuntime()
            let store = demo ? try DemoData.makeStore(runtime: runtime) : try DiskStore()
            self.store = store; self.runtime = runtime
            // Demo mode never runs collectors: it shows only synthetic records.
            service = demo ? nil : try CollectorService(store: store, runtime: runtime)
            accounts = AccountManager(store: store, runtime: runtime)
            providers = try Provider.load(from: runtime.root)
            records = try store.records()
            settings = try store.initializeTrackedProviders(providers, records: records)
            let preview = DemoData.option("--demo-select")
            selection = trackedProviders.first { $0.id == preview }?.id ?? trackedProviders.first?.id
            if demo { refreshing = CommandLine.arguments.contains("--demo-refreshing") }
            // Opening the menu bar panel or the dashboard checks right away (see refreshOnOpen).
            keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshOnOpen() }
            }
            watch(store.paths.accounts) { $0.reloadRegistries() }
            watch(store.paths.usage) { $0.reloadRecords() }
        } catch {
            store = nil; runtime = nil; service = nil; accounts = nil; self.error = error.localizedDescription
        }
        Task { self.reloadRegistries(); self.refresh() }
    }
    /// CLI logins, `agentdeck account …` and other processes change these directories; reflect them
    /// without waiting for the next refresh. Writes are atomic renames, which signal the directory.
    private func watch(_ directory: URL, _ action: @escaping @MainActor (DeckModel) -> Void) {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        var pending = false
        source.setEventHandler { [weak self] in
            guard !pending else { return }
            pending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                pending = false
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watchers.append(source)
    }
    /// A fresh check whenever the panel or dashboard is opened, unless one finished moments ago.
    /// Collectors keep their own short reuse windows, so this never floods a provider's API.
    func refreshOnOpen() {
        guard !refreshing else { return }
        if let last = lastRefresh, Date().timeIntervalSince(last) < 15 { return }
        refresh(limits: true)
    }
    func reloadRecords() {
        guard !refreshing, let store else { return }
        let stamp = lastRefresh
        Task {
            let fresh = await Task.detached { try? store.records() }.value
            if !refreshing, stamp == lastRefresh, let fresh { records = fresh }
        }
    }
    var trackedProviders: [Provider] {
        (settings.trackedProviders ?? []).compactMap { id in providers.first { $0.id == id } }
    }
    func addProvider(_ provider: Provider) {
        var ids = settings.trackedProviders ?? []
        guard !ids.contains(provider.id) else { return }
        ids.append(provider.id)
        settings.trackedProviders = ids
        selection = provider.id
        saveSettings()
        refresh(only: [provider.id])
    }
    func removeProvider(_ provider: Provider) {
        settings.trackedProviders?.removeAll { $0 == provider.id }
        if selection == provider.id { selection = trackedProviders.first?.id }
        saveSettings()
    }
    private var readyTrackedRecords: [UsageRecord] {
        let ids = Set(settings.trackedProviders ?? [])
        return records.filter { $0.ready && ids.contains($0.id) }
    }
    var menuUsageLevel: Double? {
        readyTrackedRecords.filter { !$0.isStale }.compactMap(\.peak).max()
    }
    var menuStatus: DeckMenuStatus {
        let peak = menuUsageLevel ?? 0
        if peak >= 0.95 { return .critical }
        if peak >= 0.8 { return .warning }
        if readyTrackedRecords.contains(where: \.isStale) { return .stale }
        return .normal
    }
    var menuStatusDescription: String {
        let status = menuStatus
        let usage = menuUsageLevel.map { "Highest usage: \(Deck.percent($0))" }
        guard status == .stale else {
            return [status.description, usage].compactMap { $0 }.joined(separator: ". ")
        }
        let previous = readyTrackedRecords.filter(\.isStale).sorted { $0.name < $1.name }.map {
            "\($0.name): \($0.status.isEmpty ? "Showing previous data" : $0.status)"
        }
        return (previous + (usage.map { [$0] } ?? [])).joined(separator: "\n")
    }
    var cli: URL {
        Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("agentdeck")
    }
    func reloadRegistries() {
        guard let accounts else { return }
        let supported = providers.filter(\.supportsAccounts)
        accountQueue.async {
            do {
                let fresh = try Dictionary(uniqueKeysWithValues: supported.map { ($0.id, try accounts.registry($0)) })
                DispatchQueue.main.async { if self.registries != fresh { self.registries = fresh } }
            } catch { DispatchQueue.main.async { self.error = error.localizedDescription } }
        }
    }
    func replaceSettings(_ provider: Provider, id: String) {
        guard let accounts else { return }
        accountQueue.async {
            do { try accounts.resyncSettings(provider, id: id) }
            catch { DispatchQueue.main.async { self.error = error.localizedDescription } }
        }
    }
    func use(_ provider: Provider, account: Account) {
        guard let accounts else { return }
        accountQueue.async {
            do {
                try accounts.use(provider, id: account.id)
                let registry = try accounts.registry(provider)
                DispatchQueue.main.async {
                    self.registries[provider.id] = registry
                    self.refresh(limits: true, only: [provider.id])
                }
            } catch { DispatchQueue.main.async { self.error = error.localizedDescription } }
        }
    }
    func record(_ id: String) -> UsageRecord? { records.first { $0.id == id } }
    private func publish(_ record: UsageRecord) {
        if let i = records.firstIndex(where: { $0.id == record.id }) {
            if records[i].raw != record.raw { records[i] = record }
        } else { records.append(record) }
    }
    func refresh(force: Bool = false, limits: Bool = false, only: Set<String>? = nil) {
        guard let service else { return }
        UsageRequest.enqueue(force: force, limits: limits, only: only, in: &pending)
        guard !refreshing else { return }
        timer?.cancel()
        refreshing = true
        Task {
            while !pending.isEmpty {
                let request = pending.removeFirst()
                let ids = request.targets(settings)
                if ids.isEmpty { continue }
                do {
                    let result = try await service.refresh(force: request.force, limitsOnly: request.limits, only: ids) {
                        [weak self] record in await self?.publish(record)
                    }
                    if !request.limits && request.only == nil { lastFull = Date() }
                    records = result.records
                    lastRefresh = Date()
                    reloadRegistries()
                    for event in result.events {
                        eventText = event.title + ": " + event.body
                        Task { await notify(event) }
                    }
                    if let store, !settings.syncDirectory.isEmpty {
                        let snapshot = settings
                        aggregated = await Task.detached {
                            (try? UsageSync(store: store).aggregate(settings: snapshot, records: result.records)) ?? []
                        }.value
                    } else { aggregated = [] }
                } catch { self.error = error.localizedDescription }
            }
            refreshing = false
            schedule()
        }
    }
    func schedule() {
        guard service != nil else { return }
        timer?.cancel()
        let ids = UsageRequest(force: false, limits: false, only: nil).targets(settings)
        guard !refreshing, !ids.isEmpty else { return }
        let next = RefreshSchedule.step(settings: settings, records: records.filter { ids.contains($0.id) },
                                        registries: registries, lastFull: lastFull)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next.seconds)); self?.refresh(limits: next.limitsOnly, only: next.only) }
            catch { }
        }
    }
    /// Applies a state change. Only the providers it affects are re-checked, limits only; a memo, login
    /// item or shell change must not run all collectors.
    func perform(refreshing ids: Set<String> = [], _ action: () throws -> Void) {
        do {
            try action(); reloadRegistries()
            if !ids.isEmpty { refresh(limits: true, only: ids) }
        } catch { self.error = error.localizedDescription }
    }
    func saveSettings() {
        do { try store?.saveSettings(settings); schedule() } catch { self.error = error.localizedDescription }
    }
    func recoverClaudeUsage(_ provider: Provider, record: UsageRecord, action: ClaudeUsageRecovery) {
        launch(provider, account: record.activeAccountID ?? registries[provider.id]?.active,
               login: action == .signIn, onOpen: { [weak self] in self?.recheckClaudeUsage() })
    }
    private func recheckClaudeUsage() {
        claudeRecoveryTask?.cancel()
        claudeRecoveryTask = Task { [weak self] in
            for _ in 0..<8 {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, let record = self.record("claude"), record.isStale || record.claudeUsageRecovery != nil else { return }
                self.refresh(limits: true, only: ["claude"])
            }
        }
    }
    func launch(_ provider: Provider, account: String? = nil, login: Bool = false, onOpen: (() -> Void)? = nil) {
        guard let store else { return }
        guard !demo else { error = "Demo mode shows synthetic data only; Terminal sessions are disabled."; return }
        var args: [String]
        if login {
            args = provider.supportsAccounts ? ["account", "login", provider.id] : ["login", provider.id]
            if provider.supportsAccounts, let account { args.append(account) }
        } else {
            args = ["run", provider.id]
            if let account { args += ["--account", account] }; args.append("--")
        }
        do {
            let file = try SessionLauncher.commandFile(cli: cli, arguments: args, directory: store.paths.home, store: store, closeOnSuccess: login)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: config) { _, error in
                Task { @MainActor in
                    if let error { self.error = error.localizedDescription }
                    else { onOpen?() }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    func add(_ provider: Provider, label: String) {
        guard let accounts else { return }
        perform { let account = try accounts.add(provider, label: label); launch(provider, account: account.id, login: true) }
    }
    func notify(_ event: DeckEvent) async {
        guard settings.notifications else { return }
        let center = UNUserNotificationCenter.current()
        do {
            let permitted = try await center.requestAuthorization(options: [.alert, .sound])
            guard permitted else { return }
            let content = UNMutableNotificationContent(); content.title = event.title; content.body = event.body
            try await center.add(UNNotificationRequest(identifier: event.id.uuidString, content: content, trigger: nil))
        } catch { eventText += " (Notification unavailable)" }
    }
}

