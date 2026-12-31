import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
final class FerryBarModel: ObservableObject {
    @Published var snapshot: DaemonStateSnapshot?
    @Published var isDaemonRunning = false
    @Published var lastError: String?
    @Published var activeInvite: InviteOpenedPayload?
    @Published var copiedToast: String?

    private let client = ControlClient()
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func refresh() {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let snap = try c.getState(guiClient: true)
                DispatchQueue.main.async {
                    self.snapshot = snap
                    self.isDaemonRunning = true
                    self.lastError = nil
                    if let pin = snap.activeInvitePin, let exp = snap.inviteExpiresAt {
                        self.activeInvite = InviteOpenedPayload(
                            pin: pin,
                            expiresAt: exp,
                            port: snap.port,
                            fleetToken: snap.fleetToken
                        )
                    } else if self.activeInvite != nil {
                        self.activeInvite = nil
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.isDaemonRunning = false
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    func setPolicy(_ policy: DaemonPolicy) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try c.setPolicy(policy)
                DispatchQueue.main.async { self.refresh() }
            } catch {
                DispatchQueue.main.async { self.lastError = error.localizedDescription }
            }
        }
    }

    func respondOffer(_ id: String, decision: OfferDecision) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try c.respondOffer(transferID: id, decision: decision)
                DispatchQueue.main.async { self.refresh() }
            } catch {
                DispatchQueue.main.async { self.lastError = error.localizedDescription }
            }
        }
    }

    func openInvite(minutes: UInt64 = 5) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let inv = try c.openInvite(ttlSecs: minutes * 60)
                DispatchQueue.main.async {
                    self.activeInvite = inv
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async { self.lastError = error.localizedDescription }
            }
        }
    }

    func closeInvite() {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            try? c.closeInvite()
            DispatchQueue.main.async {
                self.activeInvite = nil
                self.refresh()
            }
        }
    }

    func startDaemon() {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ferry").path,
            "/usr/local/bin/ferry",
            "/opt/homebrew/bin/ferry",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            lastError = "ferry binary not found in ~/.local/bin/ferry"
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["daemon"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.refresh()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func openInbox() {
        let path = snapshot?.inboxPath
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Ferry/Inbox").path
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyPairLink(_ token: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        copiedToast = "Pair link copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            self.copiedToast = nil
        }
    }
}

@main
struct FerryBarApp: App {
    @StateObject private var model = FerryBarModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(model: model) {
                model.openInvite(minutes: 5)
                openWindow(id: "pair")
                NSApp.activate(ignoringOtherApps: true)
            }
            .frame(width: 340)
        } label: {
            let pendingCount = model.snapshot?.pendingOffers.count ?? 0
            HStack(spacing: 3) {
                Image(systemName: pendingCount > 0 ? "tray.and.arrow.down.fill" : "paperplane.fill")
                if pendingCount > 0 {
                    Text("\(pendingCount)")
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("Pair Device with Ferry", id: "pair") {
            PairDeviceWindow(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

private struct MenuBarPopoverView: View {
    @ObservedObject var model: FerryBarModel
    let onOpenPairWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 10) {
                Circle()
                    .fill(model.isDaemonRunning ? Color.green : Color.red)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.snapshot?.name ?? "Ferry")
                        .font(.headline)
                    if let snap = model.snapshot {
                        let ip = snap.localIPs.first ?? "port \(snap.port)"
                        Text("Listening · \(ip):\(snap.port)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Daemon not running")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !model.isDaemonRunning {
                    Button("Start") { model.startDaemon() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            if let snap = model.snapshot {
                // Pending incoming transfers (Ask mode)
                if !snap.pendingOffers.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("INCOMING")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        ForEach(snap.pendingOffers) { offer in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(offer.senderName)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text("→ \(offer.destination)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(offer.summary)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                HStack(spacing: 6) {
                                    Button("Accept & Trust") {
                                        model.respondOffer(offer.transferID, decision: .acceptAndTrust)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Button("Accept") {
                                        model.respondOffer(offer.transferID, decision: .accept)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Spacer()

                                    Button("Decline") {
                                        model.respondOffer(offer.transferID, decision: .decline)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.red)
                                    .font(.caption.weight(.medium))
                                }
                            }
                            .padding(10)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }

                Divider()

                // Receive Policy
                VStack(alignment: .leading, spacing: 6) {
                    Text("Receive Policy")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("Policy", selection: Binding(
                        get: { snap.policy },
                        set: { model.setPolicy($0) }
                    )) {
                        ForEach(DaemonPolicy.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(policyDescription(snap.policy))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Quick actions
                HStack(spacing: 8) {
                    Button {
                        onOpenPairWindow()
                    } label: {
                        Label("Pair Device (QR & PIN)", systemImage: "qrcode")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    Button {
                        model.openInbox()
                    } label: {
                        Label("Inbox", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                // Recent received
                if !snap.recentReceived.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Recent Received")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(snap.recentReceived.prefix(5)) { item in
                            Button {
                                if let path = item.path {
                                    model.revealInFinder(path)
                                } else {
                                    model.openInbox()
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: iconFor(item.kind))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Text("From \(item.senderName) · \(formatBytes(item.size))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if item.path != nil {
                                        Image(systemName: "arrow.up.forward.square")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if let err = model.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                if let fid = model.snapshot?.fleetID {
                    Text("Paired · \(fid.prefix(8))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not paired yet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    private func policyDescription(_ p: DaemonPolicy) -> String {
        switch p {
        case .ask: return "My Devices auto-accept. Other nearby devices ask first."
        case .fleetOnly: return "Only paired devices can send to this Mac."
        case .open: return "Any Ferry device on LAN or Tailscale can send."
        }
    }

    private func iconFor(_ kind: String) -> String {
        switch kind {
        case "folder": return "folder.fill"
        case "text": return "text.quote"
        default: return "doc.fill"
        }
    }

    private func formatBytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}

private struct PairDeviceWindow: View {
    @ObservedObject var model: FerryBarModel

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair a Device")
                .font(.title2.bold())
            Text("Open Ferry on your iPhone, tap Devices → Scan QR Code (or enter the 6-digit PIN). Once paired, your devices auto-accept transfers.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)

            if let token = model.activeInvite?.fleetToken ?? model.snapshot?.fleetToken,
               let qr = renderQR(token) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 210, height: 210)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 14))
            } else {
                ProgressView("Preparing QR code…")
                    .frame(width: 210, height: 210)
            }

            if let inv = model.activeInvite {
                VStack(spacing: 4) {
                    Text("6-DIGIT LAN PIN")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                    Text("\(inv.pin.prefix(3))-\(inv.pin.suffix(3))")
                        .font(.system(size: 32, weight: .bold, design: .monospaced))
                }
            }

            HStack(spacing: 10) {
                if let token = model.activeInvite?.fleetToken ?? model.snapshot?.fleetToken {
                    Button("Copy Pair Link") {
                        model.copyPairLink(token)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Refresh PIN") {
                    model.openInvite(minutes: 5)
                }
                .buttonStyle(.bordered)
            }

            if let msg = model.copiedToast {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear {
            if model.activeInvite == nil {
                model.openInvite(minutes: 5)
            }
        }
        .onDisappear {
            model.closeInvite()
        }
    }

    private func renderQR(_ text: String) -> NSImage? {
        let ctx = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 210, height: 210))
    }
}
