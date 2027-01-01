import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UserNotifications

/// Native macOS UserNotification bridge so clicking a Ferry received banner reveals
/// the file in Finder (instead of osascript launching Script Editor).
final class FerryNotificationBridge: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = FerryNotificationBridge()
    private var configured = false

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func configure() {
        guard !configured, canUseUserNotifications else { return }
        configured = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func postReceived(item: RecentReceived, inboxPath: String) {
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        switch item.kind {
        case "text":
            content.title = "Ferry · Text received"
            content.body = "From \(item.senderName): \(item.title)"
        case "folder":
            content.title = "Ferry · Folder received"
            content.body = "\(item.title) from \(item.senderName) → \(item.destination)"
        default:
            content.title = "Ferry · Received"
            content.body = "\(item.title) from \(item.senderName) → \(item.destination)"
        }
        content.sound = .default
        var info: [String: String] = ["inbox": inboxPath]
        if let path = item.path {
            info["path"] = path
        }
        content.userInfo = info
        let req = UNNotificationRequest(identifier: "ferry-rx-\(item.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func postPendingOffer(_ offer: PendingOfferSummary) {
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "Ferry · From \(offer.senderName)"
        content.body = "\(offer.summary) — click Ferry in the menu bar to accept"
        content.sound = .default
        content.userInfo = ["kind": "pending_offer"]
        let req = UNNotificationRequest(identifier: "ferry-offer-\(offer.transferID)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func postPendingJoinRequest(_ join: PendingJoinSummary, fleetName: String) {
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "Ferry Fleet · \(join.name)"
        content.body = "Wants to join \"\(fleetName)\" (code \(join.safetyCode)) — click Ferry in the menu bar to approve"
        content.sound = .default
        content.userInfo = ["kind": "pending_join"]
        let req = UNNotificationRequest(identifier: "ferry-join-\(join.requestID)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        DispatchQueue.main.async {
            if let path = info["path"] as? String,
               FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } else if let inbox = info["inbox"] as? String {
                try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
                NSWorkspace.shared.open(URL(fileURLWithPath: inbox))
            }
        }
        completionHandler()
    }
}

@MainActor
final class FerryBarModel: ObservableObject {
    @Published var snapshot: DaemonStateSnapshot?
    @Published var isDaemonRunning = false
    @Published var lastError: String?
    @Published var activeInvite: InviteOpenedPayload?
    @Published var copiedToast: String?

    private let client = ControlClient()
    private var pollTask: Task<Void, Never>?
    private var hasSeededNotifications = false
    private var seenReceivedIDs: Set<String> = []
    private var seenPendingOfferIDs: Set<String> = []
    private var seenPendingJoinIDs: Set<String> = []

    init() {
        FerryNotificationBridge.shared.configure()
        startPolling()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let snap = await self.fetchState()
                let isBusy = !(snap?.activeTransfers.isEmpty ?? true)
                    || !(snap?.pendingOffers.isEmpty ?? true)
                    || !(snap?.pendingJoinRequests.isEmpty ?? true)
                let delayNs: UInt64 = isBusy ? 250_000_000 : 1_000_000_000
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }
    }

    func refresh() {
        Task { _ = await fetchState() }
    }

    private func fetchState() async -> DaemonStateSnapshot? {
        let c = client
        let result: Result<DaemonStateSnapshot, Error> = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: .success(try c.getState(guiClient: true)))
                } catch {
                    cont.resume(returning: .failure(error))
                }
            }
        }

        switch result {
        case .success(let snap):
            self.processNotifications(for: snap)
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
            return snap
        case .failure(let error):
            self.isDaemonRunning = false
            self.lastError = error.localizedDescription
            return nil
        }
    }

    private func processNotifications(for snap: DaemonStateSnapshot) {
        if !hasSeededNotifications {
            hasSeededNotifications = true
            seenReceivedIDs = Set(snap.recentReceived.map(\.id))
            seenPendingOfferIDs = Set(snap.pendingOffers.map(\.transferID))
            seenPendingJoinIDs = Set(snap.pendingJoinRequests.map(\.requestID))
            return
        }

        // Post native macOS notifications for newly received items (oldest first if batched)
        let newItems = snap.recentReceived.filter { !seenReceivedIDs.contains($0.id) }
        for item in newItems.reversed() {
            seenReceivedIDs.insert(item.id)
            FerryNotificationBridge.shared.postReceived(item: item, inboxPath: snap.inboxPath)
        }

        // Post native notifications for new Ask-mode offers
        for offer in snap.pendingOffers where !seenPendingOfferIDs.contains(offer.transferID) {
            seenPendingOfferIDs.insert(offer.transferID)
            FerryNotificationBridge.shared.postPendingOffer(offer)
        }
        let activePending = Set(snap.pendingOffers.map(\.transferID))
        seenPendingOfferIDs.formIntersection(activePending)

        // Post native notifications for new Fleet join requests
        let fleetName = snap.fleetName ?? "My Fleet"
        for join in snap.pendingJoinRequests where !seenPendingJoinIDs.contains(join.requestID) {
            seenPendingJoinIDs.insert(join.requestID)
            FerryNotificationBridge.shared.postPendingJoinRequest(join, fleetName: fleetName)
        }
        let activeJoins = Set(snap.pendingJoinRequests.map(\.requestID))
        seenPendingJoinIDs.formIntersection(activeJoins)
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

    func respondJoinRequest(_ id: String, approve: Bool) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try c.respondJoinRequest(requestID: id, approve: approve)
                DispatchQueue.main.async { self.refresh() }
            } catch {
                DispatchQueue.main.async { self.lastError = error.localizedDescription }
            }
        }
    }

    func updateFleetConfig(
        fleetName: String? = nil,
        fleetVisible: Bool? = nil,
        canApproveJoins: Bool? = nil,
        createIfMissing: Bool = false
    ) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try c.updateFleetConfig(
                    fleetName: fleetName,
                    fleetVisible: fleetVisible,
                    canApproveJoins: canApproveJoins,
                    createIfMissing: createIfMissing
                )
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
            let active = model.snapshot?.activeTransfers.first
            let pendingCount = (model.snapshot?.pendingOffers.count ?? 0)
                + (model.snapshot?.pendingJoinRequests.count ?? 0)
            HStack(spacing: 4) {
                if let active {
                    Image(systemName: "arrow.down.circle.fill")
                    if let speed = active.speedText {
                        Text("\(active.percentInt)% · \(speed)")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    } else {
                        Text("\(active.percentInt)%")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                } else {
                    Image(systemName: pendingCount > 0 ? "tray.and.arrow.down.fill" : "paperplane.fill")
                    if pendingCount > 0 {
                        Text("\(pendingCount)")
                            .monospacedDigit()
                    }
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
                // Live incoming transfers
                if !snap.activeTransfers.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("RECEIVING")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        ForEach(snap.activeTransfers) { transfer in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("From \(transfer.senderName)")
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(transfer.percentInt)%")
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.tint)
                                }
                                Text(transfer.totalItems > 1
                                     ? "\(transfer.currentFile) (\(transfer.itemIndex + 1)/\(transfer.totalItems))"
                                     : transfer.currentFile)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                ProgressView(value: transfer.fraction)
                                    .progressViewStyle(.linear)
                                HStack {
                                    Text("\(formatBytes(transfer.bytesReceived)) / \(formatBytes(transfer.totalBytes))")
                                        .monospacedDigit()
                                    Spacer()
                                    if let speed = transfer.speedText {
                                        Text(speed)
                                            .monospacedDigit()
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }

                // Pending Fleet join requests
                if !snap.pendingJoinRequests.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("FLEET JOIN REQUEST")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        ForEach(snap.pendingJoinRequests) { req in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(req.name)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text("Code \(req.safetyCode)")
                                        .font(.caption.bold().monospaced())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.tint.opacity(0.18), in: Capsule())
                                }
                                Text("\(req.platform.capitalized) wants to join \"\(snap.fleetName ?? "My Fleet")\"")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Button("Approve") {
                                        model.respondJoinRequest(req.requestID, approve: true)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Spacer()

                                    Button("Decline") {
                                        model.respondJoinRequest(req.requestID, approve: false)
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

                // Fleet configuration
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(snap.fleetID != nil ? "Fleet · \(snap.fleetName ?? "My Fleet")" : "Fleet")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if snap.fleetID == nil {
                            Button("Create Fleet") {
                                model.updateFleetConfig(
                                    fleetName: "\(snap.name)'s Fleet",
                                    fleetVisible: true,
                                    canApproveJoins: true,
                                    createIfMissing: true
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }
                    if snap.fleetID != nil {
                        Toggle("Visible on LAN (allow join requests)", isOn: Binding(
                            get: { snap.fleetVisible },
                            set: { model.updateFleetConfig(fleetVisible: $0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)

                        Toggle("This Mac can approve joins", isOn: Binding(
                            get: { snap.canApproveJoins },
                            set: { model.updateFleetConfig(canApproveJoins: $0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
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
