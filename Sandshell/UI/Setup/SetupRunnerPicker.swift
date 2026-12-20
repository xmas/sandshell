import SwiftUI

/// The setup sheet's "Runs": on this Mac or in a sandbox, two cards that say
/// what each means.
struct SetupRunnerPicker: View {
    @Binding var runner: AgentRunner

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Runs").font(.role(.meta)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                card(.mac, title: "On this Mac", symbol: "laptopcomputer", tint: .orange,
                     detail: "Starts right away, as you. Sees what you can; asks before edits.")
                card(.sandbox, title: "In a sandbox", symbol: "cube", tint: .teal,
                     detail: "Its own VM, seeing only what’s below. Needs Docker sbx.")
            }
        }
    }

    private func card(_ value: AgentRunner, title: String, symbol: String, tint: Color, detail: String) -> some View {
        let selected = runner == value
        return Button { runner = value } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(title).font(.role(.bodyEmphasis))
                    Spacer()
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(tint) }
                }
                Text(detail).font(.role(.meta)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? tint.opacity(0.1) : Color.clear)
                    .strokeBorder(selected ? tint.opacity(0.8) : Color(nsColor: .separatorColor))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(value == .mac ? "setup-runs-mac" : "setup-runs-sandbox")
    }
}

// MARK: - Add Account

/// What "Add an account to this folder" offers: the Claude accounts there are
/// (and a new one), and for each which place can have a section for it.
struct AddSectionChoices: Equatable {
    enum ID: Hashable {
        case known(AccountTitle), new
    }

    struct Account: Identifiable, Equatable {
        let id: ID
        let title: AccountTitle
        var detail: String
        /// Its section in each place; none: it can't run there.
        var places: [AgentRunner: AgentPlace] = [:]
    }

    private(set) var accounts: [Account] = []
    /// The folder's sections now: not offered again.
    let taken: Set<AgentPlace>
    /// Names taken by accounts already made.
    let names: Set<String>
    /// The Chats window: only ever on this Mac.
    let macOnly: Bool
    /// Who signs in to Claude on this Mac is set by its organization.
    let isManaged: Bool

    /// `known`: the accounts there are, each in the place it's signed in for.
    init(known: [(place: AgentPlace, title: AccountTitle, isSignedIn: Bool)], taken: Set<AgentPlace>, names: Set<String>,
         macOnly: Bool = false, isManaged: Bool = false) {
        self.taken = taken
        self.names = names
        self.macOnly = macOnly
        self.isManaged = isManaged
        for (place, title, isSignedIn) in known where !macOnly || place.isMac {
            // The same account signed in for both places is one choice.
            if let index = accounts.firstIndex(where: { $0.title == title }) {
                guard accounts[index].places[place.runner] == nil else { continue }
                accounts[index].places[place.runner] = place
                accounts[index].detail = "Signed in for your sandboxes, and on this Mac."
                continue
            }
            accounts.append(Account(id: .known(title), title: title,
                                    detail: !place.isMac ? "The sign-in all your sandboxes share."
                                        : isSignedIn ? "Signed in on this Mac." : "Not signed in yet: you’ll do that next.",
                                    places: [place.runner: place]))
        }
        accounts.append(Account(id: .new, title: AccountTitle(name: "Another subscription…"),
                                detail: "Sign in through your browser. Kept apart from your other accounts."))
    }

    @MainActor init(_ workspace: WorkspaceController) {
        let names = ClaudeAccounts.names(home: workspace.home)
        let mac = [AgentPlace.mac] + names.map { AgentPlace(runner: .mac, account: $0) }
        self.init(known: ([.sandbox] + mac).map { place in
            (place, workspace.accountTitle(place),
             !place.isMac || ClaudeAccounts.email(place.account, home: workspace.home) != nil)
        }, taken: Set(workspace.places), names: Set(names), macOnly: workspace.isChats, isManaged: ClaudeAccounts.isSignInManaged())
    }

    /// The section a choice makes; nil: it can't be added.
    func place(_ id: ID, in runner: AgentRunner, name: String = "") -> AgentPlace? {
        if id == .new { return runner == .mac && nameProblem(name) == nil && !name.isEmpty ? AgentPlace(runner: .mac, account: name) : nil }
        guard let place = accounts.first(where: { $0.id == id })?.places[runner], !taken.contains(place) else { return nil }
        return place
    }

    /// Why a place can't be picked for an account (nil: it can).
    func refusal(_ id: ID, in runner: AgentRunner) -> String? {
        if id == .new { return runner == .mac ? nil : "Not yet: your sandboxes all share one Claude sign-in." }
        guard let place = accounts.first(where: { $0.id == id })?.places[runner] else {
            return runner == .mac ? "It isn’t signed in on this Mac. Add it with Another subscription…"
                : "Not yet: your sandboxes all share one Claude sign-in."
        }
        return taken.contains(place) ? "Already in this folder." : nil
    }

    /// Both of its places have their section, or the one it has.
    func isUsedUp(_ id: ID) -> Bool {
        id != .new && accounts.first { $0.id == id }?.places.values.allSatisfy(taken.contains) == true
    }

    func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return nil }
        if names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return "There’s an account with that name." }
        return ClaudeAccounts.isValid(name) ? nil : "Use letters, numbers, dots, dashes and underscores."
    }

    /// What's picked when the dialog opens.
    var first: ID { accounts.first { !isUsedUp($0.id) }?.id ?? .new }

    /// The place picked with an account: the one that was, if it can be.
    func runner(for id: ID, keeping runner: AgentRunner) -> AgentRunner {
        refusal(id, in: runner) == nil ? runner : refusal(id, in: runner.other) == nil ? runner.other : runner
    }
}

/// "Add an account to this folder": whose Claude, and where it runs.
struct AddSectionView: View {
    let choices: AddSectionChoices
    let profile: RootProfile
    let path: String
    let onAdd: (AgentPlace) -> Void
    let onCancel: () -> Void
    @State private var account: AddSectionChoices.ID
    @State private var runner: AgentRunner
    @State private var name = ""
    @FocusState private var isNaming: Bool

    init(choices: AddSectionChoices, profile: RootProfile, path: String, onAdd: @escaping (AgentPlace) -> Void,
         onCancel: @escaping () -> Void, picked: AddSectionChoices.ID? = nil) {
        self.choices = choices
        self.profile = profile
        self.path = path
        self.onAdd = onAdd
        self.onCancel = onCancel
        let first = picked ?? choices.first
        _account = State(initialValue: first)
        _runner = State(initialValue: choices.runner(for: first, keeping: choices.macOnly ? .mac : .sandbox))
    }

    private var place: AgentPlace? { choices.place(account, in: runner, name: name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(choices.macOnly ? "Add an account to Chats" : "Add an account to this folder").font(.role(.title))
            if !choices.macOnly {
                HStack(spacing: 6) {
                    BadgeMark(color: .hex(profile.colorHex), content: .symbol(profile.icon), side: 16).accessibilityHidden(true)
                    Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            Text("Claude account").font(.role(.bodyEmphasis)).padding(.top, 16).padding(.bottom, 8)
            ScrollView {
                VStack(spacing: 8) { ForEach(choices.accounts) { accountBox($0) } }.padding(1)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 290)
            .fixedSize(horizontal: false, vertical: true)
            if choices.isManaged, account == .new {
                Label("Your organization manages Claude’s sign-in on this Mac. It may refuse another account: ask its administrator.",
                      systemImage: "building.2")
                    .font(.role(.meta)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
            }
            if !choices.macOnly {
                Text("Where it runs").font(.role(.bodyEmphasis)).padding(.top, 16).padding(.bottom, 8)
                HStack(alignment: .top, spacing: 8) {
                    placeBox(.sandbox, detail: "Sees only the folders you share.")
                    placeBox(.mac, detail: "Runs as you, with all your files.")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button("Add Account") { if let place { onAdd(place) } }
                    .keyboardShortcut(.defaultAction).disabled(place == nil)
                    .accessibilityIdentifier("add-section-confirm")
            }
            .padding(.top, 20)
        }
        .font(.role(.body))
        .padding(20)
        .frame(width: 520)
    }

    private func accountBox(_ item: AddSectionChoices.Account) -> some View {
        let used = choices.isUsedUp(item.id), selected = account == item.id
        return VStack(alignment: .leading, spacing: 0) {
            RadioBoxLabel(isSelected: selected, detail: used ? "Already in this folder." : item.detail) {
                Text(item.title.name).font(.role(.bodyEmphasis))
                if let note = item.title.note { Text(note).foregroundStyle(.secondary) }
            }
            if item.id == .new, selected {
                TextField("Name", text: $name, prompt: Text("A name for it, like “work”"))
                    .textFieldStyle(.roundedBorder).focused($isNaming).labelsHidden()
                    .accessibilityIdentifier("add-section-name")
                    .padding(.leading, 26).padding(.top, 8)
                if let problem = choices.nameProblem(name) {
                    Text(problem).font(.role(.meta)).foregroundStyle(.red).padding(.leading, 26).padding(.top, 4)
                }
            }
        }
        .radioBox(isSelected: selected, isEnabled: !used) {
            account = item.id
            runner = choices.runner(for: item.id, keeping: runner)
            isNaming = item.id == .new
        }
        .accessibilityLabel("\(item.title.text). \(used ? "Already in this folder." : item.detail)")
    }

    private func placeBox(_ value: AgentRunner, detail: String) -> some View {
        let refusal = choices.refusal(account, in: value)
        return RadioBoxLabel(isSelected: runner == value && refusal == nil, detail: refusal ?? detail) {
            Image(systemName: value.symbolName).foregroundStyle(value == .mac ? .orange : .blue)
            Text(value.placeTitle).font(.role(.bodyEmphasis))
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .radioBox(isSelected: runner == value && refusal == nil, isEnabled: refusal == nil) { runner = value }
        .accessibilityLabel("\(value.placeTitle). \(refusal ?? detail)")
        .accessibilityIdentifier(value == .mac ? "add-section-mac" : "add-section-sandbox")
    }
}

/// A radio button, its title, and a line about it.
private struct RadioBoxLabel<Title: View>: View {
    let isSelected: Bool
    let detail: String
    @ViewBuilder let title: Title

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { title }
                Text(detail).font(.role(.meta)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

private extension View {
    /// The bordered box around one choice; a click anywhere picks it.
    func radioBox(isSelected: Bool, isEnabled: Bool, pick: @escaping () -> Void) -> some View {
        padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.8) : Color(nsColor: .separatorColor))
            }
            .contentShape(.rect)
            .onTapGesture(perform: pick)
            .opacity(isEnabled ? 1 : 0.5)
            .disabled(!isEnabled)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, pick)
    }
}
