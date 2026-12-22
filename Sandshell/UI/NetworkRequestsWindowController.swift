import AppKit
import SwiftUI

/// Window ▸ Network Requests (⌥⌘K, the menu bar's Network Requests…): every
/// sandbox on this Mac waiting to reach a host, each with its answers.
@MainActor
final class NetworkRequestsWindowController: NSWindowController {
    static let shared = NetworkRequestsWindowController()

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 440),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Network Requests"
        window.contentMinSize = NSSize(width: 480, height: 260)
        let hosting = NSHostingController(rootView: NetworkRequestsView(requests: .shared))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setFrameAutosaveName("NetworkRequests")
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if requests.pending.isEmpty {
                ContentUnavailableView("No Sandbox Is Waiting", systemImage: "checkmark.shield",
                                       description: Text("When a sandbox is refused a host no rule allows, it waits here for you."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(requests.pending) { request in
                    NetworkRequestRow(request: request, since: requests.firstSeen[request.id]) { answer in
                        requests.answerAndTell(request, answer, in: NSApp.keyWindow)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 480, minHeight: 260)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(requests.pending.isEmpty ? "Network Requests"
                 : "\(requests.pending.count) request\(requests.pending.count == 1 ? "" : "s") waiting")
                .font(.role(.title))
            Text("Sandboxes only reach the hosts a rule allows. A request for any other host is refused and waits here; "
                 + "the agent gets through the next time it tries once you allow it.")
                .font(.role(.meta))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }
}

/// One waiting request: its host, the sandbox that asked, and its answers.
struct NetworkRequestRow: View {
    let request: NetworkRequest
    let since: Date?
    let onAnswer: (NetworkAnswer) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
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
                        .lineLimit(2)
                        .help(request.summary)
                }
            }
            Spacer(minLength: 8)
            Menu("Don’t Allow") {
                if request.offers("dismiss") {
                    Button("Not Now") { onAnswer(.dismiss) }
                        .help("Still refused; asked again the next time it tries")
                }
                Button("Block Everywhere") { onAnswer(.blockEverywhere) }
                    .help("No sandbox on this Mac may reach \(request.destination), and none asks again")
            } primaryAction: {
                onAnswer(request.offers("dismiss") ? .dismiss : .blockEverywhere)
            }
            .fixedSize()
            Button("Allow Everywhere") { onAnswer(.allowEverywhere) }
                .help("Every sandbox on this Mac may reach \(request.destination)")
            if request.offers("allow") {
                Button("Allow") { onAnswer(.allow) }
                    .buttonStyle(.borderedProminent)
                    .help("“\(request.sandbox)” may reach \(request.destination)")
            }
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("network-request-\(request.host)")
    }
}
