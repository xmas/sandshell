import AppKit
import SwiftUI

/// Remote Control ▸ Devices: pair a phone or another computer (a QR code, a
/// 6-digit code, or the link by AirDrop), and see or revoke paired devices.
@MainActor
final class RemoteDevicesWindowController: NSWindowController {
    static let shared = RemoteDevicesWindowController()

    private init() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                             styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        window.title = "Remote Control Devices"
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.contentMinSize = NSSize(width: 380, height: 420)
        window.contentViewController = NSHostingController(rootView: RemoteDevicesView(
            hub: .shared, devices: .shared, pairing: .shared))
        (window.contentViewController as? NSHostingController<RemoteDevicesView>)?.sizingOptions = []
        window.setFrameAutosaveName("RemoteControlDevices")
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Show the window; `pair` opens a pairing straight away.
    func show(pair: Bool = false) {
        if pair, RemotePairing.shared.current == nil { RemoteHub.shared.startPairing() }
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct RemoteDevicesView: View {
    @ObservedObject var hub: RemoteHub
    @ObservedObject var devices: RemoteDevices
    @ObservedObject var pairing: RemotePairing

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pairSection
                Divider()
                devicesSection
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Pairing

    /// Which address the device pairs at — it stays paired at that one only
    /// (a browser keeps its pairing per address): Tailscale for a phone that
    /// goes out, the home network for a computer that stays.
    @State private var pairAt: URL?
    /// The paired device whose link is open, and the address picked for it.
    @State private var reopening: UUID?
    @State private var reopenAt: URL?

    /// Where other devices can open this Mac now (its own address would only work here).
    private var reachable: [RemoteAddresses.Address] { hub.addresses.filter { $0.kind != .thisMac } }

    @ViewBuilder private var pairSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pair a Device").font(.role(.title))
            if !hub.homeNetwork { RemoteHomeNetworkRow(hub: hub) }
            if !hub.tailscaleOn { RemoteTailscaleRow(hub: hub) }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let offer = pairing.offer, offer.expires > context.date {
                    offerView(offer, now: context.date)
                } else {
                    idleView
                }
            }
        }
    }

    @ViewBuilder private var idleView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let paired = pairing.lastPaired {
                Label("Paired “\(paired.name)”", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            Text("Scan a code with your phone's camera, AirDrop the link, or type a code into Sandshell "
                 + "in the device's browser. Each pairing works once, for five minutes.")
                .font(.role(.meta)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(pairing.lastPaired == nil ? "Pair a Device" : "Pair Another Device") { hub.startPairing() }
                .keyboardShortcut(.defaultAction)
        }
    }

    private func offerView(_ offer: RemotePairing.Offer, now: Date) -> some View {
        let address = RemoteShare.picked(pairAt, in: reachable)
        let left = max(0, Int(offer.expires.timeIntervalSince(now)))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                if let address { RemoteQRCode(link: RemoteShare.link(address.url, secret: offer.secret)) }
                VStack(alignment: .leading, spacing: 6) {
                    Text("CODE").font(.role(.meta, weight: .semibold)).foregroundStyle(.secondary)
                    Text(offer.code.prefix(3) + " " + offer.code.suffix(3))
                        .font(.mark(30, weight: .semibold, monospaced: true))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("remote-pair-code")
                    Text(String(format: "Expires in %d:%02d", left / 60, left % 60))
                        .font(.role(.meta)).foregroundStyle(.secondary).monospacedDigit()
                    Text("Scan it, send the link, or open the address below and type the code.")
                        .font(.role(.meta)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let address {
                RemoteShareView(addresses: reachable, secret: offer.secret, selected: $pairAt, offersQRCode: false)
                Text(address.kind == .tailnet
                     ? "For a device with Tailscale: it reaches your chats at home or away."
                     : "For a device that stays on this Wi-Fi.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            } else if hub.homeNetwork || hub.tailscaleOn {
                Text("Starting…").font(.role(.meta)).foregroundStyle(.secondary)
            } else {
                Text("Turn on the home network or Tailscale first: the link and QR code need an address other devices can reach.")
                    .font(.role(.meta)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("New Code") { hub.startPairing() }
                Button("Stop") { hub.cancelPairing() }
            }
            .controlSize(.small)
        }
    }

    // MARK: Devices

    @ViewBuilder private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paired Devices").font(.role(.title))
            if devices.devices.isEmpty {
                Text("None yet.").font(.role(.meta)).foregroundStyle(.secondary)
            }
            ForEach(devices.devices) { device in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: Self.symbol(for: device.name)).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).font(.role(.bodyEmphasis))
                        Text(Self.detail(device)).font(.role(.meta)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(reopening == device.id ? "Done" : "Open Again…") {
                        reopening = reopening == device.id ? nil : device.id
                        reopenAt = RemoteShare.address(for: device, in: reachable)?.url
                    }
                    .controlSize(.small)
                    .help("Send “\(device.name)” the link to your chats again: AirDrop, a QR code, or Copy")
                    .accessibilityIdentifier("remote-open-again")
                    Button("Revoke") {
                        guard Alerts.confirm("Revoke “\(device.name)”?",
                                             "It won't be able to see or drive your chats until you pair it again.",
                                             confirm: "Revoke", destructive: true) else { return }
                        hub.revoke(device.id)
                    }
                    .controlSize(.small)
                }
                if reopening == device.id { reopenView(device).padding(.leading, 26) }
            }
        }
    }

    /// A paired device's way back in: the same link, no new pairing.
    @ViewBuilder private func reopenView(_ device: RemoteDevice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let address = RemoteShare.picked(reopenAt, in: reachable) {
                RemoteShareView(addresses: reachable, selected: $reopenAt)
                Text(Self.reopenNote(device, at: address))
                    .font(.role(.meta)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(hub.homeNetwork || hub.tailscaleOn
                     ? "No chat is shared right now. Turn on Remote Control in one (the antenna in its title bar), and its link shows here."
                     : "Turn on the home network or Tailscale above first.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Whether opening `address` there needs pairing again (a browser keeps it per address).
    static func reopenNote(_ device: RemoteDevice, at address: RemoteAddresses.Address) -> String {
        if let host = device.lastHost, host != address.url.host()?.lowercased() {
            return "“\(device.name)” is paired at \(host). At this address it will ask for a new code."
        }
        return "“\(device.name)” is already paired: open the link in the browser you paired, and there’s no code to type."
    }

    static func detail(_ device: RemoteDevice) -> String {
        var parts = ["Paired " + Format.ago(device.pairedAt)]
        if let seen = device.lastSeen { parts.append("last seen " + Format.ago(seen)) }
        if let address = device.lastAddress { parts.append(address) }
        return parts.joined(separator: " · ")
    }

    static func symbol(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("iphone") || n.contains("android") || n.contains("phone") { return "iphone" }
        if n.contains("ipad") { return "ipad" }
        if n.contains("windows") || n.contains("pc") { return "pc" }
        return "laptopcomputer"
    }
}
