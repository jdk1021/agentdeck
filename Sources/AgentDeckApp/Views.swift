import SwiftUI
import AppKit
import ServiceManagement
import AgentDeckCore

// MARK: - Shared helpers

extension UsageRecord {
    var balance: JSONValue? { raw["balance"].object.isEmpty ? nil : raw["balance"] }
    var topLimit: UsageLimit? { limits.max { $0.level(at: Date()) < $1.level(at: Date()) } }
}

private func compact(_ value: Double?) -> String {
    guard let value else { return "—" }
    return value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
}

private let dayParser: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()

// MARK: - Agent list

private struct AgentCatalog: View {
    @EnvironmentObject var model: DeckModel
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    let add: (Provider) -> Void

    private var results: [Provider] {
        let selected = Set(model.trackedProviders.map(\.id))
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.providers.filter {
            !selected.contains($0.id) && (term.isEmpty
                || $0.name.localizedCaseInsensitiveContains(term)
                || $0.id.localizedCaseInsensitiveContains(term))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let results = self.results
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Deck.secondary)
                TextField("Search agents", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { if let first = results.first { add(first) } }
            }
            .padding(9)
            .background(Deck.raised, in: RoundedRectangle(cornerRadius: 7))

            if results.isEmpty {
                Text(query.isEmpty ? "All agents are added." : "No agents found.")
                    .foregroundStyle(Deck.secondary)
                    .frame(maxWidth: .infinity, minHeight: 54)
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(results) { provider in
                            Button { add(provider) } label: {
                                HStack(spacing: 9) {
                                    ProviderIcon(id: provider.id, size: 22)
                                    Text(provider.name)
                                    Spacer()
                                    Image(systemName: "plus").foregroundStyle(Deck.secondary)
                                }
                                .padding(.horizontal, 7)
                                .frame(height: 32)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(AgentRowStyle())
                            .accessibilityLabel("Add \(provider.name)")
                        }
                    }
                }
                .frame(height: CGFloat(min(6, results.count)) * 33)
                .defaultScrollAnchor(.top)
            }
        }
        .font(.system(size: 13))
        .onAppear { searchFocused = true }
    }
}

private struct AgentRowStyle: ButtonStyle {
    var selected = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 7)
                    .fill(selected || configuration.isPressed ? Deck.track : hovering ? Deck.raised : .clear)
            }
            .onHover { hovering = $0 }
    }
}

private struct TrackedProviderRow: View {
    @EnvironmentObject var model: DeckModel
    let provider: Provider

    var body: some View {
        let record = model.record(provider.id)
        HStack(spacing: 8) {
            ProviderIcon(id: provider.id, size: 22)
            Text(provider.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                .minimumScaleFactor(0.8).help(provider.name)
            Spacer(minLength: 4)
            if record?.isStale == true || record?.claudeUsageRecovery != nil {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Deck.warningIcon)
                    .accessibilityLabel("Usage needs attention")
            } else if let peak = record?.peak, peak >= 0.8 {
                Image(systemName: peak >= 0.95 ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(peak >= 0.95 ? Deck.criticalIcon : Deck.warningIcon)
                    .accessibilityLabel(peak >= 0.95 ? "Usage limit nearly reached" : "Approaching a usage limit")
            }
            metric(record)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(Deck.text)
        .padding(.horizontal, 7)
        .frame(height: 35)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func metric(_ record: UsageRecord?) -> some View {
        if let record, let peak = record.peak {
            Text(Deck.percent(peak))
                .help([record.topLimit?.label, "Used"].compactMap { $0 }.joined(separator: " · "))
                .accessibilityLabel("\(Deck.percent(peak)) used")
        } else if let balance = record?.balance, let remaining = balance["remaining"].double {
            Text(Deck.money(remaining, balance["currency"].string))
                .help(balance["estimated"].bool ? "Estimated balance" : "Balance")
        } else if let record, record.ready, let prompts = record.raw["todayPrompts"].double {
            Text(compact(prompts)).help("Prompts today")
        } else {
            Text("—").foregroundStyle(Deck.secondary).accessibilityLabel("No usage data")
        }
    }
}

private struct TrackedProviderActions: View {
    @EnvironmentObject var model: DeckModel
    let provider: Provider

    var body: some View {
        if let record = model.record(provider.id), let action = record.claudeUsageRecovery {
            Button(action == .openClaude ? "Open Claude Code" : "Sign in again") {
                model.recoverClaudeUsage(provider, record: record, action: action)
            }
        }
        Button("Remove from list") { model.removeProvider(provider) }
    }
}

private struct CompactUsage {
    let limits: [UsageLimit]
    let plan: String
    let status: String
    let stale: Bool

    init(record: UsageRecord?, account: Account? = nil) {
        if let account {
            if let data = record?.accounts.first(where: { $0["id"].string == account.id }) {
                limits = data["limits"].array.compactMap(UsageLimit.init)
                plan = data["plan"].string
                status = data["usageStatusText"].string
                stale = data["stale"].bool
                return
            }
            let current = record?.activeAccountID ?? (record?.accounts.isEmpty == true ? "primary" : nil)
            if account.id != current {
                limits = []
                plan = ""
                status = ""
                stale = false
                return
            }
        }
        limits = record?.limits ?? []
        plan = record?.plan ?? ""
        status = record?.status ?? ""
        stale = record?.isStale ?? false
    }
}

private struct CompactLimitGrid: View {
    let usage: CompactUsage
    var showsReset = false

    var body: some View {
        if !usage.limits.isEmpty {
            let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10),
                                count: min(2, usage.limits.count))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 5) {
                ForEach(Array(usage.limits.enumerated()), id: \.offset) { _, limit in
                    let level = limit.level(at: Date())
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 3) {
                            Text(showsReset ? limit.label : shortLabel(limit.label))
                                .foregroundStyle(Deck.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                            Text(Deck.percent(level))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                        UsageBar(value: level, tint: usage.stale ? Deck.tertiary : nil, height: 3)
                        if showsReset, let reset = limit.resetsAt {
                            Text(Deck.resetText(reset))
                                .font(.system(size: 10)).foregroundStyle(Deck.tertiary).lineLimit(1)
                        }
                    }
                    .font(.system(size: 11))
                    .help([limit.label, limit.resetsAt.map { Deck.resetText($0) }].compactMap { $0 }.joined(separator: " · "))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(limit.label), \(Deck.percent(level)) used")
                }
            }
        }
    }

    private func shortLabel(_ label: String) -> String {
        switch label.lowercased() {
        case "session (5-hour)", "5h window", "5-hour window": return "5h"
        case "weekly (7-day)", "weekly", "7-day window": return "7d"
        case "monthly credits": return "Monthly"
        default: return label
        }
    }
}

private struct AccountSelectionButton: View {
    @EnvironmentObject var model: DeckModel
    let provider: Provider
    let account: Account
    let active: Bool

    var body: some View {
        Button {
            model.use(provider, account: account)
        } label: {
            Image(systemName: active ? "checkmark.square.fill" : "square")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? Deck.accent : Deck.tertiary)
                .frame(width: 22, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(active || account.pendingLogin)
        .accessibilityLabel(active ? "Active account, \(account.menuTitle)" : "Use \(account.menuTitle)")
        .help(active ? "Active account" : account.pendingLogin ? "Sign-in pending" : "Use for new sessions")
    }
}

private struct CompactAccountRow: View {
    let provider: Provider
    let account: Account
    let active: Bool
    let usage: CompactUsage
    var condensed = true

    var body: some View {
        HStack(spacing: 7) {
            AccountSelectionButton(provider: provider, account: account, active: active)
            identity.frame(maxWidth: .infinity, alignment: .leading)
            if condensed {
                CompactLimitGrid(usage: usage)
                    .frame(width: 156)
            } else {
                CompactLimitGrid(usage: usage, showsReset: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, condensed ? 3 : 7)
        .frame(minHeight: condensed ? 30 : 42)
    }

    private var identity: some View {
        let details = [
            account.pendingLogin ? "Sign-in pending" : usage.plan,
            condensed && !account.memo.isEmpty ? account.displayName : account.memo,
            usage.status
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(condensed && !account.memo.isEmpty ? account.memo : account.displayName)
                    .font(.system(size: 12, weight: active ? .semibold : .regular))
                    .lineLimit(1)
                if usage.stale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 10)).foregroundStyle(Deck.warningIcon)
                        .accessibilityLabel("Previous usage data")
                }
            }
            if !details.isEmpty {
                Text(details).font(.system(size: 10)).foregroundStyle(Deck.secondary)
                    .lineLimit(1)
            }
        }
        .help([account.menuTitle, usage.plan, usage.status].filter { !$0.isEmpty }.joined(separator: " · "))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Menu bar panel

private struct PanelEntry: Identifiable {
    let provider: Provider
    var account: Account?
    var active = false

    var id: String { provider.id + ":" + (account?.id ?? "") }
}

struct MenuPanel: View {
    @EnvironmentObject var model: DeckModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var adding = false
    @State private var page = 0
    private let pageSize = 7

    private var entries: [PanelEntry] {
        model.trackedProviders.flatMap { provider in
            if let registry = model.registries[provider.id], !registry.accounts.isEmpty {
                return registry.accounts.map { PanelEntry(provider: provider, account: $0, active: $0.id == registry.active) }
            }
            return [PanelEntry(provider: provider)]
        }
    }

    var body: some View {
        let entries = self.entries
        let lastPage = max(0, (entries.count - 1) / pageSize)
        let currentPage = min(page, lastPage)
        let visible = Array(entries.dropFirst(currentPage * pageSize).prefix(pageSize))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(adding ? "Add agent" : "AgentDeck").font(.system(size: 13, weight: .semibold))
                Spacer()
                if adding {
                    Button("Done") { adding = false }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                } else {
                    RefreshButton(refreshing: model.refreshing) { model.refresh(force: true, limits: true) }
                        .buttonStyle(.plain)
                    IconButton(symbol: "plus", help: "Add agent") { adding = true }
                }
            }

            if adding {
                AgentCatalog { provider in
                    model.addProvider(provider)
                    page = entries.count / pageSize
                    adding = false
                }
            } else if entries.isEmpty {
                VStack(spacing: 9) {
                    Text("No agents added").foregroundStyle(Deck.secondary)
                    Button("Add an agent") { adding = true }
                        .buttonStyle(DeckButtonStyle(kind: .secondary, compact: true))
                }
                .frame(maxWidth: .infinity, minHeight: 84)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                        if index == 0 || visible[index - 1].provider.id != entry.provider.id {
                            if index > 0 { Divider().padding(.vertical, 3) }
                            Button { showDashboard(entry.provider) } label: { providerHeader(entry.provider) }
                                .buttonStyle(AgentRowStyle())
                                .contextMenu { TrackedProviderActions(provider: entry.provider) }
                        }
                        let record = model.record(entry.provider.id)
                        let usage = CompactUsage(record: record, account: entry.account)
                        if let account = entry.account {
                            CompactAccountRow(provider: entry.provider, account: account, active: entry.active, usage: usage)
                        } else if !usage.limits.isEmpty {
                            CompactLimitGrid(usage: usage).padding(.horizontal, 6)
                        }
                    }
                }
                if lastPage > 0 {
                    HStack(spacing: 5) {
                        Spacer()
                        IconButton(symbol: "chevron.left", help: "Previous accounts and agents") { page = currentPage - 1 }
                            .disabled(currentPage == 0)
                        Text("\(currentPage + 1) / \(lastPage + 1)")
                            .monospacedDigit().foregroundStyle(Deck.secondary)
                        IconButton(symbol: "chevron.right", help: "Next accounts and agents") { page = currentPage + 1 }
                            .disabled(currentPage == lastPage)
                        Spacer()
                    }
                }
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Deck.secondary).lineLimit(2).help(error)
            }
            Divider()
            HStack(spacing: 8) {
                Button("Dashboard") { showDashboard() }.buttonStyle(.plain).keyboardShortcut("d")
                Spacer()
                IconButton(symbol: "gearshape", help: "Settings") {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain).keyboardShortcut("q").foregroundStyle(Deck.secondary)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Deck.text)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(width: 378)
        .background(Deck.card)
        .tint(Deck.accent)
    }

    private func providerHeader(_ provider: Provider) -> some View {
        let record = model.record(provider.id)
        let balance = record?.balance
        return HStack(spacing: 7) {
            ProviderIcon(id: provider.id, size: 21)
            Text(provider.name).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 5)
            if let balance, let amount = balance["remaining"].double {
                Text(Deck.money(amount, balance["currency"].string)).monospacedDigit()
                    .help(balance["estimated"].bool ? "Estimated balance" : "Balance")
            } else if let tokens = record?.raw["todayTotalTokens"].double {
                Text("\(compact(tokens)) tokens")
                    .font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(Deck.secondary)
                    .help("Tokens recorded today")
            }
            if record?.isStale == true || record?.claudeUsageRecovery != nil {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Deck.warningIcon)
                    .accessibilityLabel("Usage needs attention")
            }
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Deck.tertiary)
        }
        .padding(.horizontal, 6)
        .frame(height: 25)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func showDashboard(_ provider: Provider? = nil) {
        if let provider { model.selection = provider.id }
        openWindow(id: "dashboard")
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct ClaudeUsageRecoveryRow: View {
    @EnvironmentObject var model: DeckModel
    let provider: Provider
    let record: UsageRecord
    let action: ClaudeUsageRecovery

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let message = action == .openClaude
                ? "Claude usage is paused. Open Claude Code to renew access."
                : "Claude sign-in expired. Sign in again to resume usage updates."
            Label(message, systemImage: "exclamationmark.circle")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Deck.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action == .openClaude ? "Open Claude Code" : "Sign in again") {
                model.recoverClaudeUsage(provider, record: record, action: action)
            }
            .buttonStyle(DeckButtonStyle(kind: .secondary, compact: true))
        }
    }
}

// MARK: - Dashboard

struct Dashboard: View {
    @EnvironmentObject var model: DeckModel
    @State private var adding = false

    var body: some View {
        let agents = model.trackedProviders
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Agents").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    IconButton(symbol: "plus", help: "Add agent") { adding.toggle() }
                        .popover(isPresented: $adding, arrowEdge: .trailing) {
                            AgentCatalog { provider in
                                model.addProvider(provider)
                                adding = false
                            }
                            .padding(12).frame(width: 270)
                            .tint(Deck.accent)
                        }
                }
                .padding(.leading, 7)

                if agents.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(agents) { provider in
                                Button { model.selection = provider.id } label: { TrackedProviderRow(provider: provider) }
                                    .buttonStyle(AgentRowStyle(selected: model.selection == provider.id))
                                    .accessibilityAddTraits(model.selection == provider.id ? .isSelected : [])
                                    .contextMenu { TrackedProviderActions(provider: provider) }
                            }
                        }
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    RefreshButton(refreshing: model.refreshing) { model.refresh(force: true, limits: true) }
                        .buttonStyle(.plain)
                    Spacer()
                    SettingsLink { Image(systemName: "gearshape") }
                        .buttonStyle(.plain).help("Settings").accessibilityLabel("Settings")
                }
                .padding(.horizontal, 7)
            }
            .padding(12)
            .frame(width: 188)
            .background(Deck.sidebar)
            Divider()
            Group {
                if let provider = agents.first(where: { $0.id == model.selection }) {
                    ProviderDetail(provider: provider).id(provider.id)
                } else {
                    VStack(spacing: 10) {
                        Text("Add an agent to see its usage")
                            .font(.system(size: 17, weight: .semibold))
                        Button { adding = true } label: { Label("Add an agent", systemImage: "plus") }
                            .buttonStyle(DeckButtonStyle(kind: .secondary))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Deck.background)
        }
        .foregroundStyle(Deck.text)
        .tint(Deck.accent)
        .frame(minWidth: 740, minHeight: 480)
        .alert("AgentDeck", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

struct ProviderDetail: View {
    @EnvironmentObject var model: DeckModel
    let provider: Provider
    @State private var newLabel = ""
    @State private var showAdd = false
    @State private var syncID: String?
    @State private var renameID: String?
    @State private var renameText = ""
    @State private var tab = Tab.overview

    private enum Tab: String, CaseIterable {
        case overview = "Overview"
        case accounts = "Accounts"
        case activity = "Activity"
    }

    var record: UsageRecord? { model.record(provider.id) }
    private var activeAccount: Account? {
        guard let registry = model.registries[provider.id] else { return nil }
        return registry.accounts.first { $0.id == registry.active }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                header
                HStack(spacing: 5) {
                    ForEach(Tab.allCases.filter { $0 != .accounts || provider.supportsAccounts }, id: \.self) { item in
                        Button { tab = item } label: {
                            Text(item.rawValue)
                                .font(.system(size: 12, weight: tab == item ? .semibold : .medium))
                                .foregroundStyle(tab == item ? Deck.text : Deck.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(AgentRowStyle(selected: tab == item))
                        .accessibilityAddTraits(tab == item ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 15)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch tab {
                    case .overview: overview
                    case .accounts: accountsCard
                    case .activity: activity
                    }
                }
                .padding(24)
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .defaultScrollAnchor(.top)
            .id(tab)
        }
        .onAppear {
            if DemoData.option("--demo-scroll") == "accounts", provider.supportsAccounts { tab = .accounts }
        }
        .sheet(isPresented: $showAdd) { addSheet }
        .alert("Replace account settings?", isPresented: Binding(get: { syncID != nil }, set: { if !$0 { syncID = nil } }), presenting: syncID) { id in
            Button("Cancel", role: .cancel) {}
            Button("Replace", role: .destructive) { model.replaceSettings(provider, id: id) }
        } message: { _ in
            Text("This replaces shared preferences, including account-only MCP servers, hooks and plugins. Previous files are saved with a .previous suffix.")
        }
        .alert("Edit account memo", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
            TextField("Memo (optional)", text: $renameText)
            Button("Cancel", role: .cancel) { renameID = nil }
            Button("Save") { if let id = renameID { model.perform { try model.accounts?.rename(provider, id: id, label: renameText) } }; renameID = nil }
        }
    }

    var header: some View {
        HStack(spacing: 10) {
            ProviderIcon(id: provider.id, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.name).font(.system(size: 21, weight: .semibold)).lineLimit(1)
                let plan = CompactUsage(record: record, account: activeAccount).plan
                if !plan.isEmpty && !provider.supportsAccounts {
                    Text(plan).font(.system(size: 12)).foregroundStyle(Deck.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            if provider.executable != nil {
                Button("Open in Terminal") { model.launch(provider) }
                    .buttonStyle(DeckButtonStyle(kind: .secondary, compact: true))
            }
            Menu {
                if provider.executable != nil {
                    Button("Sign in") { model.launch(provider, login: true) }
                }
                Button("Remove from list") { model.removeProvider(provider) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Agent actions").accessibilityLabel("Agent actions")
        }
    }

    @ViewBuilder private var overview: some View {
        if let record {
            if let action = record.claudeUsageRecovery {
                ClaudeUsageRecoveryRow(provider: provider, record: record, action: action)
            } else {
                let messages = [record.status, record.authHelp].filter { !$0.isEmpty }.joined(separator: "\n")
                if !messages.isEmpty || record.isStale {
                    let text = messages.isEmpty ? "Showing previous usage data" : messages
                    Label(text, systemImage: record.isStale ? "clock.badge.exclamationmark" : "info.circle")
                        .font(.system(size: 12)).foregroundStyle(Deck.secondary).lineLimit(2).help(text)
                }
            }
        }

        if let registry = model.registries[provider.id], !registry.accounts.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                sectionTitle("Accounts and limits")
                ForEach(Array(registry.accounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 { Divider() }
                    CompactAccountRow(provider: provider, account: account, active: account.id == registry.active,
                                      usage: CompactUsage(record: record, account: account), condensed: false)
                }
            }
        } else if let record, !record.limits.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Limits")
                CompactLimitGrid(usage: CompactUsage(record: record), showsReset: true)
            }
        }

        if let record {
            if let balance = record.balance { BalanceCard(value: balance) }
            if ["todayTotalTokens", "todayPrompts", "todaySessions"].contains(where: { record.raw[$0].double != nil }) {
                Divider()
                StatsReadout(raw: record.raw, title: "Today")
            }
            if let date = record.fetchedAt {
                Text("Updated \(date.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 10)).foregroundStyle(Deck.tertiary)
                    .help(date.formatted(date: .abbreviated, time: .shortened))
            }
        } else if !provider.supportsAccounts {
            noUsage
        }
        if !model.eventText.isEmpty {
            Label(model.eventText, systemImage: "bell")
                .font(.system(size: 12)).foregroundStyle(Deck.secondary).lineLimit(2).help(model.eventText)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Deck.secondary)
    }

    private var noUsage: some View {
        Text("No usage data yet").font(.system(size: 13)).foregroundStyle(Deck.secondary)
    }

    @ViewBuilder private var activity: some View {
        let aggregate = model.aggregated.first { $0["id"].string == provider.id }
        let activeDays = record?.raw["activeDays"].double
        if let record {
            ActivityCard(raw: record.raw)
            ModelsCard(raw: record.raw)
        }
        if let activeDays {
            Label("\(compact(activeDays)) active days", systemImage: "calendar")
                .font(.system(size: 12)).foregroundStyle(Deck.secondary)
        }
        if let aggregate {
            StatsReadout(raw: aggregate, title: "Across devices")
        } else if activeDays == nil && record?.raw["recentDays"].array.isEmpty != false && record?.raw["modelUsage"].object.isEmpty != false {
            Text("No recorded activity").font(.system(size: 13)).foregroundStyle(Deck.secondary)
        }
    }

    var addSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ProviderIcon(id: provider.id, size: 40)
                Text("Add a \(provider.name) account").font(.system(size: 18, weight: .bold))
            }
            Text("Sign-in opens in Terminal in a separate home. Running sessions keep their account. General settings are copied; credentials stay separate.")
                .font(.system(size: 13)).foregroundStyle(Deck.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Your login email is the account name. Add an optional memo to tell accounts apart.")
                .font(.system(size: 12)).foregroundStyle(Deck.secondary)
            TextField("Memo (optional)", text: $newLabel).textFieldStyle(.roundedBorder).onSubmit { addAccount() }
            HStack {
                Button("Cancel") { showAdd = false }.buttonStyle(DeckButtonStyle(kind: .secondary)).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add and sign in") { addAccount() }.buttonStyle(DeckButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
    }
    func addAccount() { showAdd = false; model.add(provider, label: newLabel); newLabel = "" }

    @ViewBuilder var accountsCard: some View {
        if let registry = model.registries[provider.id] {
            DeckCard {
                VStack(alignment: .leading, spacing: 14) {
                    CardTitle(text: "Accounts", trailing: "Applies to new sessions")
                    VStack(spacing: 0) {
                        ForEach(Array(registry.accounts.enumerated()), id: \.element.id) { index, account in
                            if index > 0 { Divider().overlay(Deck.divider) }
                            accountRow(account, registry: registry)
                        }
                    }
                    HStack(spacing: 12) {
                        Text("Automatic switching").font(.system(size: 13, weight: .medium)).foregroundStyle(Deck.text)
                        Toggle("Automatic switching", isOn: Binding(get: { registry.switch == "auto" }, set: { enabled in
                            model.perform(refreshing: [provider.id]) { try model.accounts?.setMode(provider, auto: enabled, threshold: registry.threshold) }
                        })).labelsHidden().toggleStyle(.switch)
                        Spacer()
                        Stepper(value: Binding(get: { registry.threshold }, set: { value in
                            model.perform(refreshing: [provider.id]) { try model.accounts?.setMode(provider, auto: registry.switch == "auto", threshold: value) }
                        }), in: 50...100) {
                            Text("Switch at \(registry.threshold)%").font(.system(size: 13, weight: .medium)).monospacedDigit()
                        }
                    }
                    .padding(12).background(Deck.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text("Fresh accounts below the threshold are ranked by headroom, then reset time. Running sessions keep their login. When every account is exhausted the current one stays selected.")
                        .font(.system(size: 12)).foregroundStyle(Deck.tertiary).fixedSize(horizontal: false, vertical: true)
                    Button { showAdd = true } label: { Label("Add account", systemImage: "plus") }.buttonStyle(DeckButtonStyle(kind: .secondary))
                }
            }
        }
    }

    func accountRow(_ account: Account, registry: AccountRegistry) -> some View {
        let active = account.id == registry.active
        let data = record?.accounts.first { $0["id"].string == account.id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                AccountSelectionButton(provider: provider, account: account, active: active)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(account.displayName).font(.system(size: 14, weight: .semibold)).foregroundStyle(Deck.text)
                            .textSelection(.enabled)
                        if account.primary { Pill(text: "Primary") }
                        if account.pendingLogin { Pill(text: "Sign-in pending", foreground: Deck.warning, background: Deck.warningSoft) }
                    }
                    if !account.memo.isEmpty {
                        Text("Memo: \(account.memo)").font(.system(size: 12)).foregroundStyle(Deck.secondary)
                    }
                    if let plan = data?["plan"].string, !plan.isEmpty { Text(plan).font(.system(size: 12)).foregroundStyle(Deck.secondary) }
                }
                Spacer()
                Menu {
                    Button("Use for new sessions") { model.use(provider, account: account) }.disabled(account.pendingLogin)
                    Button("Open in Terminal") { model.launch(provider, account: account.id) }.disabled(account.pendingLogin)
                    Button("Sign in / Reauthenticate") { model.launch(provider, account: account.id, login: true) }
                    Button("Edit memo…") { renameID = account.id; renameText = account.memo }
                    if !account.primary {
                        Button("Replace settings from primary…") { syncID = account.id }
                        Divider()
                        Button("Remove from list", role: .destructive) { model.perform(refreshing: [provider.id]) { try model.accounts?.remove(provider, id: account.id) } }
                    }
                } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold)).foregroundStyle(Deck.secondary) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Account actions")
            }
            if let data {
                let limits = data["limits"].array.compactMap(UsageLimit.init)
                HStack(spacing: 16) {
                    ForEach(limits) { limit in
                        let level = limit.level(at: Date())
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(limit.label).font(.system(size: 11)).foregroundStyle(Deck.secondary)
                                Spacer()
                                Text(Deck.percent(level)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            }
                            UsageBar(value: level, tint: data["stale"].bool ? Deck.tertiary : nil, height: 6)
                            if let reset = limit.resetsAt {
                                Text(Deck.resetText(reset)).font(.system(size: 11)).foregroundStyle(Deck.tertiary)
                                    .help(reset.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                    }
                }
                .padding(.leading, 28)
                if !data["usageStatusText"].string.isEmpty { Text(data["usageStatusText"].string).font(.system(size: 11)).foregroundStyle(Deck.tertiary).padding(.leading, 28) }
            }
        }
        .padding(.vertical, 12)
    }
}

// MARK: - Detail cards

struct BalanceCard: View {
    let value: JSONValue
    var body: some View {
        let estimated = value["estimated"].bool
        let currency = value["currency"].string
        DeckCard {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle(text: estimated ? "Estimated balance" : "Balance")
                if let remaining = value["remaining"].double {
                    Text(Deck.money(remaining, currency)).font(.system(size: 30, weight: .bold, design: .rounded)).foregroundStyle(Deck.text)
                }
                HStack(spacing: 28) {
                    if let funded = value["funded"].double, funded > 0 { figure(estimated ? "Configured funding" : "Funded", Deck.money(funded, currency)) }
                    if let spent = value["spent"].double, spent > 0 || (value["funded"].double ?? 0) > 0 { figure(estimated ? "Rated spend" : "Spent", Deck.money(spent, currency)) }
                }
                if estimated {
                    Text("Calculated from configured funding and rated spend.")
                        .font(.system(size: 12)).foregroundStyle(Deck.tertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    func figure(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 15, weight: .semibold)).foregroundStyle(Deck.text)
            Text(name).font(.system(size: 12)).foregroundStyle(Deck.secondary)
        }
    }
}

struct StatsReadout: View {
    let raw: JSONValue
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Deck.secondary)
            HStack(spacing: 18) {
                if let tokens = raw["todayTotalTokens"].double { tile("Tokens", tokens) }
                if let prompts = raw["todayPrompts"].double { tile("Prompts", prompts) }
                if let sessions = raw["todaySessions"].double { tile("Sessions", sessions) }
            }
        }
    }

    private func tile(_ name: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(compact(value)).font(.system(size: 16, weight: .semibold, design: .monospaced))
            Text(name).font(.system(size: 10)).foregroundStyle(Deck.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ActivityCard: View {
    let raw: JSONValue
    var body: some View {
        let days = Array(raw["recentDays"].array.suffix(14))
        if !days.isEmpty {
            let values = days.map { $0["messageCount"].double ?? $0["prompts"].double ?? 0 }
            let peak = max(1, values.max() ?? 1)
            DeckCard {
                VStack(alignment: .leading, spacing: 14) {
                    CardTitle(text: "Daily activity", trailing: "messages")
                    HStack(alignment: .bottom, spacing: 8) {
                        ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                            let value = values[index]
                            let last = index == days.count - 1
                            VStack(spacing: 6) {
                                Text(value == peak || last ? compact(value) : " ").font(.system(size: 10, weight: .semibold)).foregroundStyle(Deck.secondary)
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(last ? Deck.accent : Deck.accent.opacity(0.28))
                                    .frame(height: max(4, 110 * value / peak))
                                Text(weekday(day["date"].string)).font(.system(size: 11, weight: last ? .bold : .regular))
                                    .foregroundStyle(last ? Deck.text : Deck.tertiary)
                            }
                            .frame(maxWidth: .infinity)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(day["date"].string): \(Int(value)) messages")
                        }
                    }
                    .frame(height: 150, alignment: .bottom)
                }
            }
        }
    }
    func weekday(_ value: String) -> String {
        guard let date = dayParser.date(from: value) else { return value }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}

struct ModelsCard: View {
    let raw: JSONValue
    var body: some View {
        let models = raw["modelUsage"].object
        if !models.isEmpty {
            let totals = models.mapValues { b in b["totalTokens"].double ?? ((b["inputTokens"].double ?? 0) + (b["outputTokens"].double ?? 0)) }
            let peak = max(1, totals.values.max() ?? 1)
            DeckCard {
                VStack(alignment: .leading, spacing: 14) {
                    CardTitle(text: "Models", trailing: "recorded tokens")
                    ForEach(models.keys.sorted { lhs, rhs in
                        let left = ProviderDisplayOrder.isTrailingModel(lhs), right = ProviderDisplayOrder.isTrailingModel(rhs)
                        return left == right ? (totals[lhs] ?? 0) > (totals[rhs] ?? 0) : !left
                    }, id: \.self) { name in
                        let bucket = models[name] ?? .null
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Deck.text).textSelection(.enabled)
                                Spacer()
                                Text(compact(totals[name])).font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit()
                            }
                            UsageBar(value: (totals[name] ?? 0) / peak, tint: Deck.accent.opacity(0.75), height: 6)
                            Text(["inputTokens": "in", "outputTokens": "out", "cacheReadTokens": "cache read", "cacheWriteTokens": "cache write"]
                                .sorted { $0.key < $1.key }
                                .compactMap { key, label in bucket[key].double.map { "\(label) \(compact($0))" } }
                                .joined(separator: " · "))
                                .font(.system(size: 11)).foregroundStyle(Deck.tertiary)
                        }
                    }
                    Text("Local statistics reflect what each harness keeps on this Mac.").font(.system(size: 11)).foregroundStyle(Deck.tertiary)
                }
            }
        }
    }
}

// MARK: - Settings

struct SettingsPanel: View {
    @EnvironmentObject var model: DeckModel
    @State private var keyProvider = "grok"
    @State private var secret = ""
    @State private var loginAtLaunch = SMAppService.mainApp.status == .enabled
    @State private var message = ""
    @State private var instructionsMessage = ""
    @State private var integrationShell: IntegrationShell = .zsh
    // Edited locally and applied on Return, Choose… or close: saving each keystroke would let a refresh
    // export to (and create) a half-typed folder.
    @State private var syncDraft: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section("Refresh") {
                    Stepper(value: $model.settings.refreshInterval, in: 30...3600, step: 30) {
                        row("Refresh every", "\(model.settings.refreshInterval / 60) min \(model.settings.refreshInterval % 60) s")
                    }
                    note("Limits refresh every 3 minutes near a switch. Network retries take 30 seconds. ⌘R checks quotas and can reuse local statistics.")
                    switchRow("Switch and exhaustion notifications", $model.settings.notifications)
                }
                section("macOS") {
                    switchRow("Launch at login", $loginAtLaunch).onChange(of: loginAtLaunch) { _, value in
                        // Resetting the toggle after a failure calls this again; act only on a real change.
                        guard value != (SMAppService.mainApp.status == .enabled) else { return }
                        model.perform { if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        loginAtLaunch = SMAppService.mainApp.status == .enabled
                    }
                    Picker("Terminal shell", selection: $integrationShell) {
                        ForEach(IntegrationShell.allCases) { shell in Text(shell.rawValue).tag(shell) }
                    }
                    HStack {
                        Button("Install shell integration") { model.perform { if let store = model.store { try ShellIntegration(store: store).install(cli: model.cli, shell: integrationShell) } } }
                            .buttonStyle(DeckButtonStyle(kind: .secondary))
                        Button("Remove") { model.perform { if let store = model.store { try ShellIntegration(store: store).uninstall(shell: integrationShell) } } }
                            .buttonStyle(DeckButtonStyle(kind: .plain))
                    }
                    note("Connects zsh, bash or fish to the selected account for new claude, codex and grok sessions. Shell startup files are backed up before changes. Open a new terminal after installing.")
                }
                section("Agent instructions") {
                    Button("Link and open AGENTS.md") {
                        model.perform {
                            guard let accounts = model.accounts else { return }
                            let result = try accounts.shareInstructions(providers: model.providers)
                            instructionsMessage = result.backups.isEmpty
                                ? "Instructions linked."
                                : "Previous files saved beside their links with a .bak extension."
                            NSWorkspace.shared.open(result.document)
                        }
                    }.buttonStyle(DeckButtonStyle(kind: .secondary))
                    note("Share ~/.agents/AGENTS.md across Claude Code, Codex and Grok accounts.")
                    if !instructionsMessage.isEmpty { note(instructionsMessage) }
                }
                .disabled(model.demo)
                section("Provider keys · macOS Keychain") {
                    Picker("Provider", selection: $keyProvider) {
                        ForEach(model.providers.filter { ProviderSecrets.variables[$0.id] != nil }) { Text($0.name).tag($0.id) }
                    }
                    SecureField("API key or token", text: $secret).textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Save key") { model.perform(refreshing: [keyProvider]) { try ProviderSecrets.set(provider: keyProvider, secret: secret); secret = ""; message = "Saved in the macOS Keychain." } }
                            .buttonStyle(DeckButtonStyle(kind: .primary)).disabled(secret.isEmpty)
                        Button("Remove saved key") { model.perform(refreshing: [keyProvider]) { try ProviderSecrets.set(provider: keyProvider, secret: ""); message = "Removed the key AgentDeck saved." } }
                            .buttonStyle(DeckButtonStyle(kind: .secondary))
                    }
                    note("OAuth accounts sign in with their own CLI. Keys saved here add to existing CLI credentials and environment variables.")
                }
                .disabled(model.demo)
                section("Usage across devices (optional)") {
                    HStack {
                        TextField("Sync folder — empty keeps everything on this Mac", text: Binding(
                            get: { syncDraft ?? model.settings.syncDirectory }, set: { syncDraft = $0 }))
                            .textFieldStyle(.roundedBorder).onSubmit(applySyncFolder)
                        Button("Choose…") {
                            let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
                            if panel.runModal() == .OK, let path = panel.url?.path { syncDraft = path; applySyncFolder() }
                        }.buttonStyle(DeckButtonStyle(kind: .secondary))
                    }
                    note("Only usage statistics are exported. Sign-ins, account details and conversations never leave this Mac.")
                }
                if !model.trackedProviders.isEmpty {
                    section("Collectors") {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 10) {
                            ForEach(model.trackedProviders) { provider in
                                Toggle(isOn: Binding(get: { !model.settings.disabledProviders.contains(provider.id) }, set: { enabled in
                                    model.settings.disabledProviders.removeAll { $0 == provider.id }
                                    if !enabled { model.settings.disabledProviders.append(provider.id) }
                                })) {
                                    HStack(spacing: 8) { ProviderIcon(id: provider.id, size: 20); Text(provider.name).font(.system(size: 13)) }
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                    }
                }
                section("Diagnostics") {
                    HStack {
                        Button("Copy redacted diagnostics") {
                            let failed = model.records.filter { $0.raw["collectorFailed"].bool }.map(\.id).joined(separator: ", ")
                            let text = "AgentDeck \(AgentDeckVersion.current)\nmacOS: \(ProcessInfo.processInfo.operatingSystemVersionString)\nCollectors: \(model.providers.count)\nCached: \(model.records.count)\nFailed collectors: \(failed)"
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); message = "Diagnostics copied."
                        }.buttonStyle(DeckButtonStyle(kind: .secondary))
                        if !message.isEmpty { Text(message).font(.system(size: 12)).foregroundStyle(Deck.success) }
                    }
                    note("Contains version, macOS version and collector counts only — no credentials, accounts or transcripts.")
                }
            }
            .padding(20)
        }
        .background(Deck.background)
        .tint(Deck.accent)
        .frame(width: 620, height: 720)
        .onChange(of: model.settings.refreshInterval) { _, _ in model.saveSettings() }
        .onChange(of: model.settings.notifications) { _, _ in model.saveSettings() }
        .onChange(of: model.settings.syncDirectory) { _, _ in model.saveSettings() }
        .onChange(of: model.settings.disabledProviders) { _, _ in model.saveSettings() }
        .onDisappear(perform: applySyncFolder)
    }
    func applySyncFolder() {
        guard let draft = syncDraft else { return }
        syncDraft = nil
        let path = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = path.isEmpty ? "" : URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        if value != model.settings.syncDirectory { model.settings.syncDirectory = value }
    }
    func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        DeckCard {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle(text: title)
                content()
            }
            .font(.system(size: 13))
        }
    }
    func switchRow(_ name: String, _ value: Binding<Bool>) -> some View {
        HStack { Text(name).foregroundStyle(Deck.text); Spacer(); Toggle(name, isOn: value).labelsHidden().toggleStyle(.switch) }
    }
    func row(_ name: String, _ value: String) -> some View {
        HStack { Text(name).foregroundStyle(Deck.text); Spacer(); Text(value).foregroundStyle(Deck.secondary).monospacedDigit() }
    }
    func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Deck.tertiary).fixedSize(horizontal: false, vertical: true)
    }
}
