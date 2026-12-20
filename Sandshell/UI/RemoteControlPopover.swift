import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The pane strip antenna's popover: a chat's Remote Control switch and,
/// while it's on, its address to open or share (`RemoteShareView`), the
/// networks it answers on, and pairing.
struct RemoteControlPopover: View {
    @ObservedObject var hub: RemoteHub
    @ObservedObject var devices: RemoteDevices = .shared
    let sessionID: UUID
    /// Remote Control is on for the chat.
    @State var isOn: Bool
    /// The switch was flipped.
    let setOn: (Bool) -> Void
    /// The address picked to share (nil: the likeliest).
    @State private var address: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label {
                    Text("Remote Control").font(.role(.title))
                } icon: {
                    Image(systemName: isOn ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                        .foregroundStyle(isOn ? Color.accentColor : .secondary)
                }
                Spacer(minLength: 12)
                Toggle("Remote Control", isOn: Binding(get: { isOn }, set: { isOn = $0; setOn($0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityIdentifier("remote-switch")
            }

            Text(isOn ? "Open this chat's address in a browser to follow it and drive it — send messages, "
                        + "answer the agent's questions, stop a turn."
                      : "Turn it on to follow and drive this chat from a browser.")
                .font(.role(.meta)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isOn {
                addresses
                Divider()
                RemoteHomeNetworkRow(hub: hub)
                RemoteTailscaleRow(hub: hub)
                HStack(spacing: 8) {
                    Button("Pair a Device…") { RemoteDevicesWindowController.shared.show(pair: true) }
                    if !devices.devices.isEmpty {
                        Button("\(devices.devices.count) Paired…") { RemoteDevicesWindowController.shared.show() }
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }

    @ViewBuilder private var addresses: some View {
        if hub.addresses.isEmpty {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Starting…").font(.role(.meta)).foregroundStyle(.secondary)
            }
        } else {
            RemoteShareView(addresses: hub.addresses, path: "s/\(sessionID.uuidString)", selected: $address)
        }
    }

    /// The popover's content controller, at its real size from the start: one
    /// that sizes itself only once it's up is placed for a taller first guess
    /// and ends up far below the antenna. It follows the content after that
    /// (the addresses show when Remote Control goes on).
    @MainActor static func controller(_ view: RemoteControlPopover) -> NSViewController {
        let host = NSHostingController(rootView: view)
        let size = host.sizeThatFits(in: NSSize(width: 360, height: 2000))
        host.view.frame.size = size
        host.preferredContentSize = size
        host.sizingOptions = [.preferredContentSize]
        return host
    }
}

/// An address of this Mac's Remote Control, and every way to get it to a
/// device: AirDrop, a QR code, Copy, the Share menu — or open it here. The one
/// view for it: a chat's address (the antenna's popover), a pairing link, and
/// opening Sandshell again on a device that's already paired.
struct RemoteShareView: View {
    let addresses: [RemoteAddresses.Address]
    /// What to open there ("s/<id>": a chat; "": the list of chats).
    var path = ""
    /// A pairing link's one-time secret.
    var secret: String?
    /// The address picked, by its base URL (nil: `RemoteShare.likeliest`).
    @Binding var selected: URL?
    /// Off where the QR code is already on show (pairing).
    var offersQRCode = true
    @State private var showsQRCode = false
    @State private var copied: URL?

    var body: some View {
        if let address = RemoteShare.picked(selected, in: addresses) {
            let link = RemoteShare.link(address.url, path: path, secret: secret)
            VStack(alignment: .leading, spacing: 8) {
                pickers(address)
                Text(address.url.appending(path: path).absoluteString)   // (a secret isn't for reading)
                    .font(.role(.code))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("remote-url")
                HStack(spacing: 8) {
                    if address.kind == .thisMac {
                        Button("Open in Browser") { NSWorkspace.shared.open(link) }
                    } else {
                        Button("AirDrop…") { AirDrop.shared.send(link) }
                            .help("AirDrop the link to your iPhone, iPad or another Mac")
                            .accessibilityIdentifier("remote-airdrop")
                        if offersQRCode {
                            Button(showsQRCode ? "Hide QR Code" : "QR Code") { showsQRCode.toggle() }
                                .help("Scan it with the device’s camera")
                                .accessibilityIdentifier("remote-qr")
                        }
                    }
                    Button(copied == link ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.absoluteString, forType: .string)
                        copied = link
                    }
                    if address.kind != .thisMac { ShareLink(item: link) { Text("Share…") } }
                }
                .controlSize(.small)
                if offersQRCode, showsQRCode, address.kind != .thisMac { RemoteQRCode(link: link) }
            }
        }
    }

    /// Which network; then, where this Mac has both a name and IPs there, which of them.
    @ViewBuilder private func pickers(_ address: RemoteAddresses.Address) -> some View {
        let kinds = RemoteShare.kinds(addresses)
        if kinds.count > 1 {
            Picker("Network", selection: Binding(get: { address.kind }, set: { kind in
                selected = addresses.first { $0.kind == kind }?.url
            })) {
                ForEach(kinds, id: \.self) { kind in
                    Text(addresses.first { $0.kind == kind }?.title ?? "").tag(kind)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("remote-network")
        } else {
            Text(address.title.uppercased()).font(.role(.meta, weight: .semibold)).foregroundStyle(.secondary)
        }
        let same = addresses.filter { $0.kind == address.kind }
        if same.count > 1 {
            Picker("Address", selection: Binding(get: { address.url }, set: { selected = $0 })) {
                ForEach(same, id: \.url) { Text($0.url.host() ?? $0.url.absoluteString).tag($0.url) }
            }
            .controlSize(.small).fixedSize()
            .help("If a device can’t open the name, try the number")
        }
    }
}

/// `RemoteShareView`'s choices.
enum RemoteShare {
    /// The networks there are addresses on, in order.
    static func kinds(_ addresses: [RemoteAddresses.Address]) -> [RemoteAddresses.Address.Kind] {
        addresses.map(\.kind).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The address to show: the one picked while it's still there, else the
    /// likeliest to be wanted — one other devices can reach, Tailscale's first.
    static func picked(_ url: URL?, in addresses: [RemoteAddresses.Address]) -> RemoteAddresses.Address? {
        addresses.first { $0.url == url }
            ?? addresses.first { $0.kind == .tailnet }
            ?? addresses.first { $0.kind == .homeNetwork }
            ?? addresses.first
    }

    /// The address a paired device knows this Mac by: its browser keeps the
    /// pairing for that address alone. Where it last came in, or (a device last
    /// seen before that was kept) the network it came in from.
    static func address(for device: RemoteDevice, in addresses: [RemoteAddresses.Address]) -> RemoteAddresses.Address? {
        if let host = device.lastHost { return addresses.first { $0.url.host()?.lowercased() == host } }
        guard let from = device.lastAddress else { return nil }
        let tailnet = isTailnet(from)
        return addresses.first { $0.kind == (tailnet ? .tailnet : .homeNetwork) }
    }

    /// Tailscale's ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
    static func isTailnet(_ ip: String) -> Bool {
        if ip.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64..<128).contains(parts[1])
    }

    /// `base` + the path, and a pairing secret after `#` (it never reaches the server).
    static func link(_ base: URL, path: String = "", secret: String? = nil) -> URL {
        let url = path.isEmpty ? base : base.appending(path: path)
        return secret.flatMap { URL(string: url.absoluteString + "#" + $0) } ?? url
    }
}

/// A link as a QR code, for a device's camera.
struct RemoteQRCode: View {
    let link: URL

    var body: some View {
        if let image = Self.image(link.absoluteString) {
            Image(nsImage: image).interpolation(.none).resizable()
                .frame(width: 148, height: 148)
                .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("QR code for the link")
        }
    }

    static func image(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        // A bitmap with several pixels a module: drawn from Core Image at one
        // each, it's blurred when it's scaled up.
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// Sends a link by AirDrop, from the window in front.
@MainActor
final class AirDrop: NSObject, NSSharingServiceDelegate {
    static let shared = AirDrop()

    /// The AirDrop being sent. A sharing service has to outlive `perform`: one
    /// let go straight after leaves its transfer at "Waiting…" and never says
    /// how it ended.
    private var service: NSSharingService?
    private weak var window: NSWindow?

    func send(_ url: URL) {
        // From a popover, its window: the popover closes as AirDrop comes up.
        let key = NSApp.keyWindow
        window = key?.parent ?? key
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: [url]) else {
            return Alerts.inform("Can’t AirDrop the link", "Turn on AirDrop in Control Center, or use the QR code or Copy instead.",
                                 style: .warning, in: window)
        }
        self.service = service
        service.delegate = self
        service.perform(withItems: [url])
    }

    func sharingService(_ sharingService: NSSharingService, sourceWindowForShareItems items: [Any],
                        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>) -> NSWindow? {
        window
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        if service === sharingService { service = nil }
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        if service === sharingService { service = nil }
        let error = error as NSError
        guard !(error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError) else { return }
        Alerts.inform("The link wasn’t sent", error.localizedDescription, style: .warning, in: window)
    }
}
