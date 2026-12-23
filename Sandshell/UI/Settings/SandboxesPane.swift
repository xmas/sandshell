import SwiftUI

/// Settings ▸ Sandboxes: every `sbx` sandbox on the machine (a folder's own
/// sandbox settings are its Folder Settings ▸ Sandbox), each expandable to
/// show what it was built with (agent + mounts), with run / stop / rebuild /
/// delete actions.
struct SandboxesPaneView: View {
    @ObservedObject var controller: WorkspaceController
    @State private var pendingDelete: Sandbox?
    /// Expanded rows, by name: Stop/Run moves a row between the sections
    /// (a new row view), and it should stay open under the cursor.
    @State private var expanded: Set<String> = []

    /// Running sandboxes shown above, stopped/inactive ones below.
    private var running: [Sandbox] { controller.allSandboxes.filter { $0.isRunning } }
    private var inactive: [Sandbox] { controller.allSandboxes.filter { !$0.isRunning } }

    var body: some View {
        Form {
            Section {
                if let error = controller.sandboxesError {
                    Text("Couldn’t list sandboxes: \(error)")
                        .font(.role(.meta)).foregroundStyle(.red).textSelection(.enabled)
                        .accessibilityIdentifier("sandboxes-error")
                }
                if controller.sandboxesLoading && controller.allSandboxes.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading sandboxes…").foregroundStyle(.secondary)
                    }
                } else if controller.allSandboxes.isEmpty && controller.sandboxesError == nil {
                    Text("No sandboxes yet — open a session to create one.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Sandboxes")
                    if controller.sandboxesLoading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") { controller.refreshSandboxes() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Refresh")
                        .accessibilityIdentifier("sandboxes-refresh")
                }
            }
            if !running.isEmpty {
                Section("Running (\(running.count))") {
                    ForEach(running) { sb in
                        SandboxRow(sb: sb, controller: controller, expanded: $expanded[contains: sb.name]) {
                            pendingDelete = sb
                        }
                    }
                }
            }
            if !inactive.isEmpty {
                Section("Inactive (\(inactive.count))") {
                    ForEach(inactive) { sb in
                        SandboxRow(sb: sb, controller: controller, expanded: $expanded[contains: sb.name]) {
                            pendingDelete = sb
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .settingsPaneFrame()
        .onAppear { controller.refreshSandboxes() }
        .confirmationDialog("Delete “\(pendingDelete?.name ?? "")”?", item: $pendingDelete) { sb in
            Button("Delete Sandbox", role: .destructive) { controller.deleteSandbox(sb.name) }
                .accessibilityIdentifier("sandbox-confirm-delete")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("sandbox-cancel-delete")
        } message: { _ in
            Text("""
                Removes the container (sbx rm -f) and ends any session running in it. \
                Workspace files on disk are not affected.
                """)
        }
    }
}

private extension Set {
    /// Whether `member` is in the set, as a settable flag: true inserts it,
    /// false removes it (so a row can bind to `$expanded[contains: name]`).
    subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set { if newValue { insert(member) } else { remove(member) } }
    }
}

/// Folder Settings ▸ Accounts: which Claude account the folder's sandboxes use
/// — this Mac's `~/.claude`, or one of its own (`ClaudeAccounts`), say a
/// personal one on a work Mac whose Claude is managed.
struct ClaudeAccountRow: View {
    @ObservedObject var controller: WorkspaceController
    @State private var naming = false
    @State private var newName = ""
    /// sbx's global Anthropic credential would stand in for the account's own sign-in.
    @State private var overridden = false

    private static let thisMac = "\u{0}mac"
    private static let newAccount = "\u{0}new"

    private var names: [String] {
        var names = ClaudeAccounts.names(home: controller.home)
        if let current = controller.claudeAccount, !names.contains(current) { names.append(current) }
        return names
    }

    private var sandbox: String { controller.containerName(for: .claude) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(selection: Binding(get: { controller.claudeAccount ?? Self.thisMac }, set: { pick in
                if pick == Self.newAccount {
                    newName = ""
                    naming = true
                } else {
                    controller.setClaudeAccount(pick == Self.thisMac ? nil : pick)
                }
            })) {
                Text("This Mac’s (~/.claude)").tag(Self.thisMac)
                ForEach(names, id: \.self) { Text($0).tag($0) }
                Divider()
                Text("New Account…").tag(Self.newAccount)
            } label: {
                Text("Claude account")
                Text("For this folder’s sandboxes. sbx keeps one Claude sign-in for all of them, so another account here needs an "
                     + "API key of its own. To use it on this Mac instead, choose Add Account at the foot of the sidebar. Takes effect "
                     + "when the sandbox is next rebuilt.")
            }
            .accessibilityIdentifier("sandboxes-claude-account")
            if overridden, let account = controller.claudeAccount {
                Label(ClaudeAccounts.sandboxNote(account: account, sandbox: sandbox), systemImage: "exclamationmark.triangle.fill")
                    .font(.role(.meta))
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if controller.claudeAccount != nil {
                Button("Rebuild Now") { controller.rebuildAll() }
                    .help("Make this folder’s sandboxes again with the account’s folder mounted (running sessions stop)")
            }
        }
        .alert("New Claude Account", isPresented: $naming) {
            TextField("personal", text: $newName)
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                if ClaudeAccounts.isValid(name) { controller.setClaudeAccount(name) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A name for its folder: letters, digits, “.”, “_” and “-”.")
        }
        .task(id: controller.claudeAccount) {
            guard controller.claudeAccount != nil else { overridden = false; return }
            let scopes = await SbxClient.shared.anthropicSecretScopes(sandbox: sandbox)
            overridden = scopes.global && !scopes.own
        }
    }
}

// MARK: - Settings ▸ Network

/// Every sandbox's network rules in one grid: a row per host, a column for all
/// sandboxes and one for each, how often it was called in each cell. A click
/// on a cell changes it.
struct NetworkRulesPane: View {
    @State var model = NetworkRulesModel()
    @ObservedObject var requests = NetworkRequests.shared
    @State private var query = ""
    @State private var adding = false
    /// Patterns whose hosts are listed, and whether sbx's own rules are.
    @State private var unfolded: Set<String> = []
    @State private var showsBuiltIn = false
    @AppStorage("networkRulesByCalls") private var byCalls = true

    private static let rowHeight: CGFloat = 32
    private static let margin: CGFloat = 16

    private struct Widths {
        var host: CGFloat = 240, all: CGFloat = 132
        var sandboxes: [CGFloat] = []
        var total: CGFloat { host + all + sandboxes.reduce(0, +) }
    }

    /// Hosts and names whole.
    private var widths: Widths {
        func wide(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
        let hosts = model.grid.rows.flatMap { row in [wide(row.id, .role(.code))] + row.hosts.map { wide($0.id, .role(.code)) + 16 } }
        return Widths(host: min(max((hosts.max() ?? 0) + 44, 220), 480),
                      sandboxes: model.grid.sandboxes.map { max(wide($0, .role(.meta, weight: .semibold)) + 20, 118) })
    }

    var body: some View {
        let widths = widths
        VStack(alignment: .leading, spacing: 12) {
            bar
            if !requests.pending.isEmpty { waiting }
            grid(widths)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(.rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
            legend
        }
        .padding(Self.margin)
        .frame(width: paneWidth(widths), height: InspectorMetrics.paneHeight)
        .task {
            while !Task.isCancelled {
                await model.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: requests.pending) { Task { await model.load() } }
    }

    private func paneWidth(_ widths: Widths) -> CGFloat {
        let screen = NSScreen.main?.visibleFrame.width ?? 1200
        return min(max(widths.total + Self.margin * 2 + 18, InspectorMetrics.paneWidth + 20), screen - 60)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Text(model.grid.isOpen ? "Any other host is allowed" : "Any other host is refused, and you’re asked")
                .fixedSize()
            Spacer(minLength: 12)
            Picker("Sort", selection: $byCalls) {
                Text("Most Called").tag(true)
                Text("Name").tag(false)
            }
            .fixedSize()
            TextField("Find a host", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
                .accessibilityIdentifier("network-rules-find")
            Button("Add Rule…") { adding = true }
                .popover(isPresented: $adding, arrowEdge: .bottom) {
                    NetworkRuleForm(sandboxes: model.grid.sandboxes) { host, sandbox, choice in
                        adding = false
                        tell(host) { await model.add(host, in: sandbox, to: choice) }
                    }
                }
                .accessibilityIdentifier("network-rules-add")
        }
    }

    private var waiting: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text("\(requests.pending.count) request\(requests.pending.count == 1 ? " is" : "s are") waiting for you")
            Spacer()
            Button("Answer…") { NetworkRequestsWindowController.shared.show() }
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
    }

    private var legend: some View {
        HStack(spacing: 6) {
            Text(counted)
            Spacer()
            Text("A block always wins. Click a cell to change it.")
        }
        .font(.role(.meta)).foregroundStyle(.secondary)
    }

    /// What the numbers are.
    private var counted: String {
        guard let first = model.grid.rows.compactMap(\.total.first).min() else { return "No calls counted yet." }
        return "The numbers are calls since \(first.formatted(.dateTime.month().day())), refused ones too. Filled: a rule set right there."
    }

    // MARK: The grid

    @ViewBuilder private func grid(_ widths: Widths) -> some View {
        let sections = model.grid.sections(matching: query, byCalls: byCalls)
        if sections.isEmpty {
            Group {
                if !model.hasLoaded {
                    ProgressView()
                } else if model.failed {
                    ContentUnavailableView("Couldn’t Read the Rules", systemImage: "network.slash",
                                           description: Text("sbx didn’t say what its network rules are. Is it set up and running?"))
                } else if query.isEmpty {
                    ContentUnavailableView("No Rules Yet", systemImage: "network",
                                           description: Text("Hosts show here once a sandbox calls one, or you add a rule."))
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { space in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                        Section {
                            ForEach(sections, id: \.section) { section, rows in
                                title(section, rows, widths)
                                if section != .builtIn || showsBuiltIn || !query.isEmpty {
                                    ForEach(rows) { row in
                                        line(row, widths)
                                        if unfolded.contains(row.id) {
                                            ForEach(row.hosts) { line($0, widths, isUnder: true) }
                                        }
                                    }
                                }
                            }
                        } header: {
                            header(widths)
                        }
                    }
                    .frame(width: max(widths.total, space.size.width), alignment: .leading)
                    .frame(minHeight: space.size.height, alignment: .top)
                }
            }
        }
    }

    private func header(_ widths: Widths) -> some View {
        HStack(spacing: 0) {
            Text("Host").padding(.leading, 26)
                .frame(width: widths.host, height: Self.rowHeight, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
                .stays()
            Text("All Sandboxes").frame(width: widths.all)
            ForEach(Array(zip(model.grid.sandboxes, widths.sandboxes)), id: \.0) { name, width in
                Text(name).frame(width: width)
            }
        }
        .font(.role(.meta, weight: .semibold))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private func title(_ section: NetworkGrid.Section, _ rows: [NetworkGrid.Row], _ widths: Widths) -> some View {
        let words = switch section {
        case .yours: "Your Rules"
        case .called: "Called, With No Rule"
        case .kits: "From Kits"
        case .organization: "From Your Organization"
        case .builtIn: "Built In"
        }
        Group {
            if section == .builtIn, query.isEmpty {
                let calls = rows.reduce(0) { $0 + $1.total.total }
                Button { showsBuiltIn.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.mark(8, weight: .bold)).rotationEffect(.degrees(showsBuiltIn ? 90 : 0))
                        Text("\(words): \(rows.count) hosts sbx allows, \(calls.formatted()) calls")
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("network-rules-built-in")
            } else {
                Text(words)
            }
        }
        .font(.role(.meta, weight: .semibold))
        .foregroundStyle(.secondary)
        .fixedSize()
        .padding(.leading, 10)
        .frame(width: widths.host, height: Self.rowHeight, alignment: .bottomLeading)
        .padding(.bottom, 5)
        .stays()
    }

    private func line(_ row: NetworkGrid.Row, _ widths: Widths, isUnder: Bool = false) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                if row.hosts.isEmpty {
                    Color.clear.frame(width: 14, height: 14)
                } else {
                    let isOpen = unfolded.contains(row.id)
                    Button { if isOpen { unfolded.remove(row.id) } else { unfolded.insert(row.id) } } label: {
                        Image(systemName: "chevron.right").font(.mark(8, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 14, height: 14).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isOpen ? "Hide the hosts called under \(row.id)" : "Show the hosts called under \(row.id)")
                }
                Text(row.id).font(.role(.code)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(isUnder ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            .padding(.leading, isUnder ? 24 : 8)
            .frame(width: widths.host, height: Self.rowHeight, alignment: .leading)
            .help(row.id)
            .background(Color(nsColor: .controlBackgroundColor))
            .stays()
            cell(row, nil, widths.all)
                .background(.primary.opacity(0.04))
            ForEach(Array(zip(model.grid.sandboxes, widths.sandboxes)), id: \.0) { cell(row, $0, $1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
    }

    private func cell(_ row: NetworkGrid.Row, _ sandbox: String?, _ width: CGFloat) -> some View {
        NetworkRuleCell(host: row.id, sandbox: sandbox, state: model.grid.state(of: row, in: sandbox),
                        until: model.until(row, in: sandbox),
                        calls: sandbox.map { row.calls[$0] ?? NetworkCalls() } ?? row.total,
                        isAsking: requests.pending.contains { $0.sandbox == sandbox && NetworkRule.key($0.destination) == row.id },
                        isChanging: model.changing.contains(NetworkRulesModel.changeKey(row, sandbox))) { choice in
            tell(row.id) { await set(row, sandbox, choice) }
        }
        .frame(width: width, height: Self.rowHeight)
    }

    /// A host that's being asked about is answered as it is everywhere else,
    /// which takes the request off sbx's list too.
    private func set(_ row: NetworkGrid.Row, _ sandbox: String?, _ choice: NetworkChoice) async -> String? {
        let asking = requests.pending.first { NetworkRule.key($0.destination) == row.id && (sandbox == nil || $0.sandbox == sandbox) }
        let answer: NetworkAnswer? = switch choice {
        case .allow: sandbox == nil ? .allowEverywhere : .allow
        case .allowForHour: .allowForNow
        case .block: sandbox == nil ? .blockEverywhere : .block
        case .noRule: nil
        }
        guard let asking, let answer, asking.answers.contains(answer) else { return await model.set(row, in: sandbox, to: choice) }
        let problem = await requests.answer(asking, answer)
        await model.load()
        return problem
    }

    private func tell(_ host: String, _ change: @escaping () async -> String?) {
        let window = NSApp.keyWindow
        Task {
            guard let problem = await change() else { return }
            Alerts.inform("Couldn’t change \(host)", problem, style: .warning, in: window)
        }
    }
}

private extension View {
    /// Keeps to the leading edge while the grid scrolls sideways under it.
    func stays() -> some View {
        visualEffect { content, geometry in content.offset(x: max(0, -geometry.frame(in: .scrollView).minX)) }
            .zIndex(1)
    }
}

/// A host in a sandbox (or in all): what it is there, and how often it was
/// called. Filled when the rule is that cell's own; plain when it follows
/// from another.
struct NetworkRuleCell: View {
    let host: String
    /// Nil: all sandboxes.
    let sandbox: String?
    let state: NetworkGrid.State
    /// Allowed only until then.
    let until: Date?
    let calls: NetworkCalls
    let isAsking: Bool
    let isChanging: Bool
    let onPick: (NetworkChoice) -> Void
    @State private var isHovered = false

    /// What it says, its symbol, and its color.
    var look: (word: String, symbol: String?, color: Color) {
        if isAsking { return ("Asking", "questionmark", .orange) }
        switch state.decision {
        case .blocked: return (state.isOwn ? "Block" : "blocked", "nosign", .red)
        case .allowed:
            if state.isOwn, let until { return ("\(max(1, Int((until.timeIntervalSinceNow / 60).rounded(.up)))) min", "clock", .orange) }
            return (state.isOwn ? "Allow" : "allowed", "checkmark", .green)
        case .none:
            if state.own != nil { return ("Partly", "circle.lefthalf.filled", .secondary) }
            return (sandbox == nil ? "–" : "asks", nil, .secondary)
        }
    }

    private var isFilled: Bool { state.isOwn || isAsking }

    var body: some View {
        let look = look
        Button(action: showMenu) {
            HStack(spacing: 5) {
                if isChanging {
                    ProgressView().controlSize(.mini)
                } else if let symbol = look.symbol {
                    Image(systemName: symbol).font(.mark(9, weight: .bold)).foregroundStyle(look.color)
                }
                Text(look.word).font(.role(.meta, weight: isFilled ? .semibold : .regular))
                    .foregroundStyle(isFilled ? .primary : .secondary)
                if calls.total > 0 {
                    Text(Format.tokens(calls.total)).font(.role(.code)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(isFilled ? look.color.opacity(0.2) : .clear, in: .rect(cornerRadius: 6))
            .overlay { if isHovered { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.6)) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isChanging)
        .onHover { isHovered = $0 }
        .help(details)
        .accessibilityLabel("\(host) in \(sandbox ?? "all sandboxes")")
        .accessibilityValue(look.word == "–" ? "no rule" : look.word)
        .accessibilityHint(details)
    }

    /// Where the rule is from, and the calls, in full.
    var details: String {
        var lines: [String] = []
        switch state.own?.source {
        case .kit?: lines.append("From a kit")
        case .organization?: lines.append("From your organization")
        case .builtIn?: lines.append("sbx’s own rule")
        case .yours? where state.own?.isPartial == true: lines.append("A rule for some requests only")
        case .yours?, nil: if state.decision != .none, !state.isOwn { lines.append("From a rule for all sandboxes, or a wider one") }
        }
        if calls.total > 0 {
            lines.append([calls.letThrough > 0 ? "\(calls.letThrough.formatted()) let through" : nil,
                          calls.refused > 0 ? "\(calls.refused.formatted()) refused" : nil].compactMap(\.self).joined(separator: ", "))
            if let last = calls.last { lines.append("Last called \(Format.ago(last))") }
        } else {
            lines.append("Never called")
        }
        return lines.joined(separator: "\n")
    }

    /// What it can be set to there.
    func menu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "\(host) in \(sandbox.map { "“\($0)”" } ?? "All Sandboxes")"))
        if state.isBlockedForAll {
            let note = NSMenuItem("Blocked in all sandboxes, which always wins")
            note.isEnabled = false
            menu.addItem(note)
        }
        let own = state.own.flatMap { $0.isPartial ? nil : $0 }
        func add(_ title: String, _ choice: NetworkChoice, on: Bool, enabled: Bool = true) {
            let item = NSMenuItem(title) { onPick(choice) }
            item.state = on ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        // (A kit's or an organization's rule isn't yours to change; a block of your own beats it.)
        add("Allow", .allow, on: own?.blocks == false && until == nil, enabled: !state.isBlockedForAll)
        if sandbox != nil {
            add("Allow for 1 Hour", .allowForHour, on: own?.blocks == false && until != nil, enabled: !state.isBlockedForAll)
        }
        add("Block", .block, on: own?.blocks == true)
        menu.addItem(.separator())
        add("Remove Rule", .noRule, on: false, enabled: own.map { [.yours, .builtIn].contains($0.source) } ?? false)
        return menu
    }

    private func showMenu() { menu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
}

/// Add Rule…: a host, where, and whether it's let through.
private struct NetworkRuleForm: View {
    let sandboxes: [String]
    let onAdd: (String, String?, NetworkChoice) -> Void
    @State private var typed = ""
    @State private var sandbox: String?
    @State private var choice = NetworkChoice.allow

    private var host: String? { NetworkRule.host(typed: typed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Host", text: $typed, prompt: Text("example.com or **.example.com"))
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
                .accessibilityIdentifier("network-rule-host")
            Picker("In", selection: $sandbox) {
                Text("All Sandboxes").tag(String?.none)
                Divider()
                ForEach(sandboxes, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Rule", selection: $choice) {
                Text("Allow").tag(NetworkChoice.allow)
                Text("Block").tag(NetworkChoice.block)
            }
            .pickerStyle(.segmented)
            HStack {
                Text("**. in front covers every host under it.").font(.role(.meta)).foregroundStyle(.secondary)
                Spacer()
                Button("Add", action: add).keyboardShortcut(.defaultAction).disabled(host == nil)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private func add() {
        if let host { onAdd(host, sandbox, choice) }
    }
}
