import AppKit
import SwiftUI

/// Window ▸ Network Requests (⌥⌘K, the menu bar's Network Requests…): every
/// sandbox on this Mac waiting to reach a host, each with its answers. Nothing
/// in it wraps or is cut short: it's never narrower than its longest line (a
/// line wider than the screen scrolls).
@MainActor
final class NetworkRequestsWindowController: NSWindowController {
    static let shared = NetworkRequestsWindowController()

    /// The least the window's content can be, whatever is waiting.
    static let minimumSize = NSSize(width: 480, height: 260)

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 440),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Network Requests"
        window.contentMinSize = Self.minimumSize
        let hosting = NSHostingController(rootView: NetworkRequestsView(requests: .shared))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setFrameAutosaveName("NetworkRequests")
        super.init(window: window)
        hosting.rootView = NetworkRequestsView(requests: .shared) { [weak self] in self?.fit(lines: $0) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// How wide the content has to be for lines `width` wide, on a screen
    /// with room for `available`.
    static func contentWidth(lines width: CGFloat, available: CGFloat) -> CGFloat {
        min(max(width.rounded(.up), minimumSize.width), max(available, minimumSize.width))
    }

    /// Keep the window at least as wide as its longest line, on the screen.
    private func fit(lines width: CGFloat) {
        guard let window else { return }
        let screen = (window.screen ?? .main)?.visibleFrame
        let needed = Self.contentWidth(lines: width, available: screen?.width ?? width)
        window.contentMinSize = NSSize(width: needed, height: Self.minimumSize.height)
        let content = window.contentRect(forFrameRect: window.frame)
        guard content.width < needed else { return }
        var frame = window.frame
        frame.size.width += needed - content.width
        if let screen { frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width)) }
        window.setFrame(frame, display: true)
    }

    /// Show the window (and look again: it may be a while since the last poll).
    func show() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        Task { await NetworkRequests.shared.refresh() }
    }
}

struct NetworkRequestsView: View {
    @ObservedObject var requests: NetworkRequests
    /// Told how wide the longest line is, margins included, as it changes.
    var onLongestLine: (CGFloat) -> Void = { _ in }
    @State private var longestLine: CGFloat = 0

    private static let margin: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if requests.pending.isEmpty {
                ContentUnavailableView("No Sandbox Is Waiting", systemImage: "checkmark.shield",
                                       description: Text("When a sandbox is refused a host no rule allows, it waits here for you."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onPreferenceChange(LongestLine.self) { width in
            MainActor.assumeIsolated {
                // A mouse's scroll bar takes its width from the lines.
                let scroller = NSScroller.preferredScrollerStyle == .legacy
                    ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
                longestLine = width + Self.margin * 2
                onLongestLine(longestLine + scroller)
            }
        }
    }

    /// Not a `List`: a row there is as wide as the list, whatever its text needs.
    private var list: some View {
        GeometryReader { space in
            ScrollView(longestLine > space.size.width ? [.horizontal, .vertical] : .vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(requests.pending) { request in
                        if request.id != requests.pending.first?.id { Divider() }
                        NetworkRequestRow(request: request, since: requests.firstSeen[request.id]) { answer in
                            requests.answerAndTell(request, answer, in: NSApp.keyWindow)
                        }
                    }
                }
                .padding(Self.margin)
                .frame(minWidth: longestLine, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(requests.pending.isEmpty ? "Network Requests"
                 : "\(requests.pending.count) request\(requests.pending.count == 1 ? "" : "s") waiting")
                .font(.role(.title))
            VStack(alignment: .leading, spacing: 2) {
                Text("Sandboxes only reach the hosts a rule allows; any other is refused and waits here.")
                Text("Once you allow it, the agent gets through the next time it tries.")
            }
            .font(.role(.meta))
            .foregroundStyle(.secondary)
        }
        .wholeLines()
        .padding(Self.margin)
    }
}

/// The widest of the lines that have to be shown whole.
private struct LongestLine: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension View {
    /// At its full size, never wrapped or cut short, and counted in the window's width.
    func wholeLines() -> some View {
        fixedSize().background {
            GeometryReader { Color.clear.preference(key: LongestLine.self, value: $0.size.width) }
        }
    }
}

/// One waiting request: its host, the sandbox that asked and sbx's reason, a
/// line each, with the answers under them so they take no room from the text.
struct NetworkRequestRow: View {
    let request: NetworkRequest
    let since: Date?
    let onAnswer: (NetworkAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            facts.wholeLines()
            answers.wholeLines()
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("network-request-\(request.host)")
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(request.host)
                .font(.role(.code))
                .textSelection(.enabled)
                .help(request.target)
            HStack(spacing: 6) {
                Label(request.sandbox, systemImage: "shippingbox")
                if let since { Text("· \(Format.ago(since))") }
            }
            .font(.role(.meta))
            .foregroundStyle(.secondary)
            if !request.summary.isEmpty {
                Text(request.summary)
                    .font(.role(.meta))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// Where, then what: a line for the sandbox that asked and one for all of
    /// them, so no button has to say both.
    private var answers: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            row("This sandbox", [.block, .allow, .allowForNow])
            row("All sandboxes", [.blockEverywhere, .allowEverywhere])
        }
    }

    private func row(_ scope: String, _ answers: [NetworkAnswer]) -> some View {
        GridRow {
            Text(scope)
                .font(.role(.meta))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
            ForEach(answers.filter(request.answers.contains), id: \.self) { answer in
                button(answer)
                    .help(answer.explanation(request))
                    .accessibilityLabel(answer.title(sandbox: request.sandbox))
            }
        }
    }

    @ViewBuilder private func button(_ answer: NetworkAnswer) -> some View {
        let button = Button { onAnswer(answer) } label: { Text(answer.verb).frame(maxWidth: .infinity) }
        if answer == .allow { button.buttonStyle(.borderedProminent) } else { button }
    }
}
