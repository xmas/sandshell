import SwiftUI

/// A searchable grid over `SymbolCatalog` for picking any symbol. Bind a symbol
/// name; choosing one selects it and dismisses.
struct SymbolPickerView: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var query = ""

    private let cols = Array(repeating: GridItem(.fixed(42), spacing: 8), count: 8)

    var body: some View {
        let symbols = SymbolCatalog.available(matching: query)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search symbols", text: $query).textFieldStyle(.plain)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(symbols, id: \.self) { s in
                        Button { choose(s) } label: {
                            Label(SymbolCatalog.spokenName(s), systemImage: s)
                                .labelStyle(.iconOnly)
                                .font(.symbol(.body))

                                .frame(width: 42, height: 42)
                                .background(selection == s ? Color.accentColor : Color.secondary.opacity(0.12),
                                            in: .rect(cornerRadius: 8))
                                .overlay {
                                    if differentiateWithoutColor && selection == s {
                                        RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary, lineWidth: 2)
                                    }
                                }
                                .foregroundStyle(selection == s ? Color.white : Color.primary)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection == s ? .isSelected : [])
                    }
                }
                .padding(12)
            }
            .overlay {
                if symbols.isEmpty { ContentUnavailableView.search(text: query.trimmingCharacters(in: .whitespaces)) }
            }
        }
        .frame(width: 470, height: 440)
    }

    private func choose(_ symbol: String) {
        selection = symbol
        dismiss()
    }
}

/// A session's color and icon, under its badge in the sidebar: a color, and a
/// symbol, or a letter or number (or an emoji). Each counts as it's picked.
struct SessionLookView: View {
    let agent: AgentKind
    /// The color it has with none picked (a canvas gives it one; nil: its agent's).
    let given: DesignColor?
    let onChange: (DesignColor?, SessionIcon?) -> Void
    @State private var tint: DesignColor?
    @State private var icon: SessionIcon?
    @State private var text: String
    @State private var query = ""

    private static let columns = Array(repeating: GridItem(.fixed(30), spacing: 6), count: 8)

    init(_ session: Session, onChange: @escaping (DesignColor?, SessionIcon?) -> Void) {
        (agent, self.onChange) = (session.agent, onChange)
        given = session.isDesign ? .fallback(for: session.id) : nil
        let icon = session.icon
        _tint = State(initialValue: session.badgeTint)
        _icon = State(initialValue: icon)
        let text = if case .text(let text)? = icon { text } else { "" }
        _text = State(initialValue: text)
    }

    private var color: NSColor { tint?.color ?? agent.badgeColor }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                BadgeMark(color: color, content: agent.badgeContent(icon), side: 34)
                    .accessibilityHidden(true)
                TextField("Letter or number", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: text) { _, typed in
                        if typed.count > SessionIcon.maxLength { return text = String(typed.prefix(SessionIcon.maxLength)) }
                        if let typed = SessionIcon(typed: typed) { pick(typed) } else if case .text? = icon { pick(nil) }
                    }
                    .accessibilityIdentifier("session-look-text")
                Button("Reset") { reset() }
                    .disabled(icon == nil && tint == given)
                    .help("Back to the icon and color it came with")
                    .accessibilityIdentifier("session-look-reset")
            }
            HStack(spacing: 8) {
                ForEach(DesignColor.allCases, id: \.self) { choice in
                    Button { tint = choice; onChange(tint, icon) } label: {
                        Circle().fill(Color(nsColor: choice.color))
                            .frame(width: 22, height: 22)
                            .overlay {
                                if tint == choice {
                                    Image(systemName: "checkmark").font(.mark(11, weight: .bold)).foregroundStyle(.white)
                                }
                            }
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .help(choice.title)
                    .accessibilityLabel(choice.title)
                    .accessibilityAddTraits(tint == choice ? .isSelected : [])
                }
            }
            TextField("Search symbols", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("session-look-search")
            let symbols = SymbolCatalog.available(matching: query)
            ScrollView {
                LazyVGrid(columns: Self.columns, spacing: 6) {
                    ForEach(symbols, id: \.self) { symbol in
                        IconSwatch(symbol: symbol, isSelected: icon == .symbol(symbol), tint: color.hexString) {
                            text = ""
                            pick(.symbol(symbol))
                        }
                        .help(SymbolCatalog.spokenName(symbol))
                        .accessibilityLabel(SymbolCatalog.spokenName(symbol))
                    }
                }
            }
            .frame(height: 176)
            .overlay {
                if symbols.isEmpty { Text("No Symbols").font(.role(.body)).foregroundStyle(.secondary) }
            }
        }
        .padding(14)
        .frame(width: 316)
        .accessibilityIdentifier("session-look")
    }

    private func pick(_ choice: SessionIcon?) {
        guard icon != choice else { return }
        icon = choice
        onChange(tint, icon)
    }

    private func reset() {
        (tint, icon, text) = (given, nil, "")
        onChange(nil, nil)
    }
}
