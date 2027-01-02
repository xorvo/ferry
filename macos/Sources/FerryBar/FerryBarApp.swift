import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UserNotifications

// MARK: - Xorvo / Cheers Design Tokens (Adaptive Dark / Light)

private func adaptiveColor(_ light: Int, _ dark: Int) -> Color {
    Color(
        nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        }
    )
}

private enum Xorvo {
    static let canvas = adaptiveColor(0xFDFEFB, 0x080908)
    static let panel = adaptiveColor(0xF4F5F1, 0x121312)
    static let pressed = adaptiveColor(0xE5F4CD, 0x26311B)
    static let ink = adaptiveColor(0x171914, 0xFCFCF9)
    static let readInk = adaptiveColor(0x484B43, 0xBBBDB8)
    static let muted = adaptiveColor(0x676A61, 0xA5A7A3)
    static let accent = adaptiveColor(0x366408, 0xC1FC4C)
    static let onAccent = adaptiveColor(0xFFFFFF, 0x142000)
    static let ember = adaptiveColor(0xAB5007, 0xFFB26C)
    static let track = adaptiveColor(0xDEDFD8, 0x30332D)

    static let width: CGFloat = 400
    static let height: CGFloat = 486
    static let inset: CGFloat = 21
    static let marker: CGFloat = 5
    static let pressEdge: CGFloat = 3
    static let progressHeight: CGFloat = 2
}

// MARK: - Tightly-Anchored Menu Bar NSPopover (Cheers Pattern)

private extension NSPopover {
    func showBelowMenuItem(_ button: NSView) -> AnyCancellable? {
        guard let anchor = button.window, let content = contentViewController else { return nil }
        contentSize = content.view.fittingSize
        show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

        // Re-anchor if the menu bar shifts so the arrow stays locked directly to the icon.
        let center = NotificationCenter.default
        return center.publisher(for: NSWindow.didMoveNotification, object: anchor)
            .merge(with: center.publisher(for: NSWindow.didResizeNotification, object: anchor))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak button] _ in
                guard let self, self.isShown, let button else { return }
                self.positioningRect = button.bounds
            }
    }
}

// MARK: - Native macOS Notifications with Inline Approve/Decline & Finder Reveal

final class FerryNotificationBridge: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = FerryNotificationBridge()

    private enum Category {
        static let join = "ferry.join"
        static let offer = "ferry.offer"
    }

    private enum Action {
        static let joinApprove = "ferry.join.approve"
        static let joinDecline = "ferry.join.decline"
        static let offerTrust = "ferry.offer.trust"
        static let offerAccept = "ferry.offer.accept"
        static let offerDecline = "ferry.offer.decline"
    }

    private var configured = false
    var onOpenPopover: (@MainActor () -> Void)?
    var onRespondJoin: (@MainActor (String, Bool) -> Void)?
    var onRespondOffer: (@MainActor (String, OfferDecision) -> Void)?
    var onAuthStatusChanged: (@MainActor (UNAuthorizationStatus) -> Void)?

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func configure() {
        guard !configured, canUseUserNotifications else { return }
        configured = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let joinCategory = UNNotificationCategory(
            identifier: Category.join,
            actions: [
                UNNotificationAction(identifier: Action.joinApprove, title: "Approve", options: []),
                UNNotificationAction(identifier: Action.joinDecline, title: "Decline", options: [.destructive]),
            ],
            intentIdentifiers: [],
            options: []
        )
        let offerCategory = UNNotificationCategory(
            identifier: Category.offer,
            actions: [
                UNNotificationAction(identifier: Action.offerTrust, title: "Accept & Trust", options: []),
                UNNotificationAction(identifier: Action.offerAccept, title: "Accept Once", options: []),
                UNNotificationAction(identifier: Action.offerDecline, title: "Decline", options: [.destructive]),
            ],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([joinCategory, offerCategory])

        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            self?.refreshAuthStatus()
        }
    }

    func refreshAuthStatus() {
        guard canUseUserNotifications else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                self?.onAuthStatusChanged?(status)
            }
        }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func postReceived(item: RecentReceived, inboxPath: String) {
        let title: String
        let body: String
        switch item.kind {
        case "text":
            title = "Ferry · Text received"
            body = "From \(item.senderName): \(item.title)"
        case "folder":
            title = "Ferry · Folder received"
            body = "\(item.title) from \(item.senderName) → \(item.destination)"
        default:
            title = "Ferry · Received"
            body = "\(item.title) from \(item.senderName) → \(item.destination)"
        }
        var info: [String: String] = ["kind": "received", "inbox": inboxPath]
        if let path = item.path { info["path"] = path }
        deliver(id: "ferry-rx-\(item.id)", title: title, body: body, category: nil, userInfo: info, autoSurfaceOnDenied: false)
    }

    func postPendingOffer(_ offer: PendingOfferSummary) {
        deliver(
            id: "ferry-offer-\(offer.transferID)",
            title: "Ferry · From \(offer.senderName)",
            body: "\(offer.summary) → \(offer.destination)",
            category: Category.offer,
            userInfo: ["kind": "pending_offer", "transfer_id": offer.transferID],
            autoSurfaceOnDenied: true
        )
    }

    func postPendingJoinRequest(_ join: PendingJoinSummary, fleetName: String) {
        deliver(
            id: "ferry-join-\(join.requestID)",
            title: "Ferry Fleet · \(join.name)",
            body: "Wants to join \"\(fleetName)\" · Code \(join.safetyCode)",
            category: Category.join,
            userInfo: ["kind": "pending_join", "request_id": join.requestID],
            autoSurfaceOnDenied: true
        )
    }

    private func deliver(
        id: String,
        title: String,
        body: String,
        category: String?,
        userInfo: [String: String],
        autoSurfaceOnDenied: Bool
    ) {
        guard canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor in self?.onAuthStatusChanged?(status) }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = userInfo
            if let category { content.categoryIdentifier = category }
            let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            center.add(req)

            // If macOS notifications are currently blocked/unapproved for Ferry.app,
            // surface the anchored menu bar popover immediately for interactive requests
            // so the user never misses a Fleet join or Ask transfer!
            if autoSurfaceOnDenied && status != .authorized && status != .provisional {
                Task { @MainActor in
                    self?.onOpenPopover?()
                }
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let actionID = response.actionIdentifier
        Task { @MainActor in
            if let reqID = info["request_id"] as? String {
                switch actionID {
                case Action.joinApprove:
                    self.onRespondJoin?(reqID, true)
                case Action.joinDecline:
                    self.onRespondJoin?(reqID, false)
                default:
                    self.onOpenPopover?()
                }
            } else if let transferID = info["transfer_id"] as? String {
                switch actionID {
                case Action.offerTrust:
                    self.onRespondOffer?(transferID, .acceptAndTrust)
                case Action.offerAccept:
                    self.onRespondOffer?(transferID, .accept)
                case Action.offerDecline:
                    self.onRespondOffer?(transferID, .decline)
                default:
                    self.onOpenPopover?()
                }
            } else if let path = info["path"] as? String,
                      FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } else if let inbox = info["inbox"] as? String {
                try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
                NSWorkspace.shared.open(URL(fileURLWithPath: inbox))
            } else {
                self.onOpenPopover?()
            }
        }
        completionHandler()
    }
}

// MARK: - View Model

enum FerryBarPage: Equatable {
    case main
    case pair
    case settings
}

@MainActor
final class FerryBarModel: ObservableObject {
    @Published var snapshot: DaemonStateSnapshot?
    @Published var isDaemonRunning = false
    @Published var lastError: String?
    @Published var activeInvite: InviteOpenedPayload?
    @Published var copiedToast: String?
    @Published var page: FerryBarPage = .main
    @Published var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    @Published var updateState: FerryUpdateState = .idle

    var onStatusAppearanceChanged: (() -> Void)?
    var onClosePopover: (() -> Void)?

    private let client = ControlClient()
    private var pollTask: Task<Void, Never>?
    private var hasSeededNotifications = false
    private var seenReceivedIDs: Set<String> = []
    private var seenPendingOfferIDs: Set<String> = []
    private var seenPendingJoinIDs: Set<String> = []

    init() {
        let bridge = FerryNotificationBridge.shared
        bridge.onAuthStatusChanged = { [weak self] status in
            self?.notificationAuthStatus = status
        }
        bridge.onRespondJoin = { [weak self] id, approve in
            self?.respondJoinRequest(id, approve: approve)
        }
        bridge.onRespondOffer = { [weak self] id, decision in
            self?.respondOffer(id, decision: decision)
        }
        bridge.configure()
        bridge.refreshAuthStatus()
        startPolling()
    }

    var totalPendingCount: Int {
        (snapshot?.pendingOffers.count ?? 0) + (snapshot?.pendingJoinRequests.count ?? 0)
    }

    func startPolling() {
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

    func navigateBack() -> Bool {
        guard page != .main else { return false }
        if page == .pair { closeInvite() }
        page = .main
        return true
    }

    func openPairPage() {
        page = .pair
        openInvite(minutes: 5)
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
            self.onStatusAppearanceChanged?()
            return snap
        case .failure(let error):
            self.isDaemonRunning = false
            self.lastError = error.localizedDescription
            self.onStatusAppearanceChanged?()
            return nil
        }
    }

    private func processNotifications(for snap: DaemonStateSnapshot) {
        if !hasSeededNotifications {
            hasSeededNotifications = true
            seenReceivedIDs = Set(snap.recentReceived.map(\.id))
        } else {
            let newItems = snap.recentReceived.filter { !seenReceivedIDs.contains($0.id) }
            for item in newItems.reversed() {
                seenReceivedIDs.insert(item.id)
                FerryNotificationBridge.shared.postReceived(item: item, inboxPath: snap.inboxPath)
            }
        }

        for offer in snap.pendingOffers where !seenPendingOfferIDs.contains(offer.transferID) {
            seenPendingOfferIDs.insert(offer.transferID)
            FerryNotificationBridge.shared.postPendingOffer(offer)
        }
        seenPendingOfferIDs.formIntersection(Set(snap.pendingOffers.map(\.transferID)))

        let fleetName = snap.fleetName ?? "My Fleet"
        for join in snap.pendingJoinRequests where !seenPendingJoinIDs.contains(join.requestID) {
            seenPendingJoinIDs.insert(join.requestID)
            FerryNotificationBridge.shared.postPendingJoinRequest(join, fleetName: fleetName)
        }
        seenPendingJoinIDs.formIntersection(Set(snap.pendingJoinRequests.map(\.requestID)))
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
        fleetHub: Bool? = nil,
        createIfMissing: Bool = false
    ) {
        let c = client
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try c.updateFleetConfig(
                    fleetName: fleetName,
                    fleetVisible: fleetVisible,
                    canApproveJoins: canApproveJoins,
                    fleetHub: fleetHub,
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
        copiedToast = "Invite link copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            self.copiedToast = nil
        }
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.2"
    }

    func checkForUpdates() {
        updateState = .checking
        let current = currentVersion
        Task {
            do {
                let release = try await FerryMacUpdater.checkLatest(currentVersion: current)
                if let release {
                    self.updateState = .available(release)
                } else {
                    self.updateState = .upToDate(current)
                }
            } catch {
                self.updateState = .failed(error.localizedDescription)
            }
        }
    }

    func installUpdate(_ release: FerryMacRelease) {
        updateState = .installing("Downloading v\(release.version)…")
        Task {
            do {
                try await FerryMacUpdater.downloadAndInstall(release) { stage in
                    Task { @MainActor in self.updateState = .installing(stage) }
                }
                self.updateState = .upToDate(release.version)
            } catch {
                self.updateState = .failed(error.localizedDescription)
            }
        }
    }
}

struct FerryMacRelease: Equatable {
    let version: String
    let downloadURL: URL
    let assetName: String
}

enum FerryUpdateState: Equatable {
    case idle
    case checking
    case upToDate(String)
    case available(FerryMacRelease)
    case installing(String)
    case failed(String)
}

enum FerryMacUpdater {
    static var archSuffix: String {
        #if arch(arm64)
        return "Darwin-arm64"
        #else
        return "Darwin-x86_64"
        #endif
    }

    static func checkLatest(currentVersion: String) async throws -> FerryMacRelease? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/xorvo/ferry/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("FerryMac/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "FerryUpdate", code: code, userInfo: [NSLocalizedDescriptionKey: "GitHub returned HTTP \(code)"])
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            throw NSError(domain: "FerryUpdate", code: 1, userInfo: [NSLocalizedDescriptionKey: "Malformed release metadata"])
        }
        let latest = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard isNewer(latest, than: currentVersion) else {
            return nil
        }
        let wantAsset = "ferry-\(archSuffix).tar.gz"
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        guard let match = assets.first(where: { ($0["name"] as? String) == wantAsset }),
              let urlStr = match["browser_download_url"] as? String,
              let url = URL(string: urlStr) else {
            throw NSError(domain: "FerryUpdate", code: 2, userInfo: [NSLocalizedDescriptionKey: "v\(latest) has no \(wantAsset) asset yet"])
        }
        return FerryMacRelease(version: latest, downloadURL: url, assetName: wantAsset)
    }

    static func downloadAndInstall(_ release: FerryMacRelease, onStage: @escaping @Sendable (String) -> Void) async throws {
        let (tmpFile, response) = try await URLSession.shared.download(from: release.downloadURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "FerryUpdate", code: 3, userInfo: [NSLocalizedDescriptionKey: "Download failed"])
        }
        onStage("Installing v\(release.version)…")
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let tgzPath = workDir.appendingPathComponent(release.assetName)
        try FileManager.default.moveItem(at: tmpFile, to: tgzPath)

        // Extract and run install.sh asynchronously so the new Ferry.app replaces and relaunches cleanly.
        let script = """
        set -eu
        tar -xzf "\(tgzPath.path)" -C "\(workDir.path)"
        DIR="$(find "\(workDir.path)" -maxdepth 1 -type d -name 'ferry-*' | head -n1)"
        [ -n "$DIR" ] && "$DIR/install.sh"
        rm -rf "\(workDir.path)"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script]
        try proc.run()
    }

    private static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}

// MARK: - Ferry Monochrome Twin-Wing Status Icon (Template NSImage)

private enum FerryStatusIcon {
    static func make(size: CGFloat = 16) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let s = rect.width / 24.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * s, y: y * s) }

            let upper = NSBezierPath()
            upper.move(to: pt(3.03, 3.03))
            upper.line(to: pt(7.87, 3.03))
            upper.curve(to: pt(10.23, 3.74), controlPoint1: pt(8.70, 3.03), controlPoint2: pt(9.52, 3.27))
            upper.line(to: pt(20.97, 10.58))
            upper.curve(to: pt(20.61, 11.65), controlPoint1: pt(21.56, 10.94), controlPoint2: pt(21.32, 11.65))
            upper.line(to: pt(14.48, 11.65))
            upper.curve(to: pt(12.71, 12.47), controlPoint1: pt(13.77, 11.65), controlPoint2: pt(13.18, 12.00))
            upper.line(to: pt(11.29, 14.12))
            upper.curve(to: pt(9.64, 14.01), controlPoint1: pt(10.82, 14.60), controlPoint2: pt(10.11, 14.60))
            upper.line(to: pt(2.56, 3.98))
            upper.curve(to: pt(3.03, 3.03), controlPoint1: pt(2.21, 3.50), controlPoint2: pt(2.56, 3.03))
            upper.close()
            NSColor.black.setFill()
            upper.fill()

            let lower = NSBezierPath()
            lower.move(to: pt(20.50, 13.53))
            lower.curve(to: pt(20.73, 14.60), controlPoint1: pt(21.09, 13.53), controlPoint2: pt(21.32, 14.24))
            lower.line(to: pt(10.23, 20.38))
            lower.curve(to: pt(7.87, 20.97), controlPoint1: pt(9.52, 20.73), controlPoint2: pt(8.70, 20.97))
            lower.line(to: pt(3.03, 20.97))
            lower.curve(to: pt(2.56, 19.91), controlPoint1: pt(2.56, 20.97), controlPoint2: pt(2.21, 20.38))
            lower.line(to: pt(6.81, 15.42))
            lower.curve(to: pt(8.58, 14.71), controlPoint1: pt(7.28, 14.95), controlPoint2: pt(7.87, 14.71))
            lower.line(to: pt(11.06, 14.71))
            lower.curve(to: pt(12.83, 14.01), controlPoint1: pt(11.76, 14.71), controlPoint2: pt(12.35, 14.48))
            lower.line(to: pt(13.30, 13.53))
            lower.close()
            NSColor.black.withAlphaComponent(0.52).setFill()
            lower.fill()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Ferry"
        return img
    }
}

// MARK: - AppKit Menu Bar Controller (Zero-Gap NSPopover)

@MainActor
final class FerryMenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model = FerryBarModel()
    private var keyMonitor: Any?
    private var anchorObservation: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let button = statusItem.button
        button?.target = self
        button?.action = #selector(toggle)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button?.imagePosition = .imageLeading

        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: FerryPopoverRoot(model: model))

        model.onStatusAppearanceChanged = { [weak self] in
            self?.refreshStatusButton()
        }
        model.onClosePopover = { [weak self] in
            self?.popover.performClose(nil)
        }
        FerryNotificationBridge.shared.onOpenPopover = { [weak self] in
            self?.presentPopover(page: .main)
        }

        refreshStatusButton()
    }

    private func refreshStatusButton() {
        guard let button = statusItem.button else { return }
        if let active = model.snapshot?.activeTransfers.first {
            button.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Ferry receiving")
            let text = active.speedText.map { " \(active.percentInt)% · \($0)" } ?? " \(active.percentInt)%"
            button.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                ]
            )
            button.toolTip = "Ferry receiving \(active.currentFile) (\(active.percentInt)%)"
        } else if model.totalPendingCount > 0 {
            button.image = FerryStatusIcon.make(size: 16)
            button.attributedTitle = NSAttributedString(
                string: " \(model.totalPendingCount)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                ]
            )
            button.toolTip = "Ferry · \(model.totalPendingCount) awaiting approval"
        } else {
            button.image = FerryStatusIcon.make(size: 16)
            button.title = ""
            let fleet = model.snapshot?.fleetName ?? "Ferry"
            button.toolTip = model.isDaemonRunning ? "Ferry · \(fleet)" : "Ferry (daemon stopped)"
        }
    }

    private func presentPopover(page: FerryBarPage? = nil) {
        guard let button = statusItem.button else { return }
        if let page {
            if page == .pair { model.openPairPage() } else { model.page = page }
        }
        FerryNotificationBridge.shared.refreshAuthStatus()
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown {
            anchorObservation = popover.showBelowMenuItem(button)
            guard popover.isShown else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.popover.isShown else { return event }
                if event.keyCode == 53 { // Escape
                    if self.model.navigateBack() { return nil }
                    self.popover.performClose(nil)
                    return nil
                }
                return event
            }
        }
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            // Clear initial first responder so AppKit doesn't draw a blue focus ring on open.
            window.makeFirstResponder(nil)
            DispatchQueue.main.async { [weak window] in
                window?.makeFirstResponder(nil)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        anchorObservation = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if model.page == .pair {
            model.closeInvite()
        }
        model.page = .main
    }

    @objc private func toggle() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let entries: [(String, Selector)] = [
                ("Open Ferry", #selector(openMain)),
                ("Add to Fleet (QR & PIN)…", #selector(openPair)),
                ("Open Inbox", #selector(openInbox)),
                ("Settings…", #selector(openSettings)),
                ("Quit Ferry", #selector(quitApp)),
            ]
            for (title, sel) in entries {
                if title == "Quit Ferry" { menu.addItem(.separator()) }
                let item = menu.addItem(withTitle: title, action: sel, keyEquivalent: "")
                item.target = self
            }
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            presentPopover()
        }
    }

    @objc private func openMain() { presentPopover(page: .main) }
    @objc private func openPair() { presentPopover(page: .pair) }
    @objc private func openSettings() { presentPopover(page: .settings) }
    @objc private func openInbox() { model.openInbox() }
    @objc private func quitApp() { NSApp.terminate(nil) }
}

@main
enum FerryBarMain {
    static func main() {
        let app = NSApplication.shared
        let controller = FerryMenuController()
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        withExtendedLifetime(controller) {
            app.run()
        }
    }
}

// MARK: - Queue Press Button Style (Cheers Language)

private struct XorvoRowButtonStyle: ButtonStyle {
    var selected = false
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed || selected
                    ? Xorvo.pressed
                    : hovered ? Xorvo.ink.opacity(0.05) : Color.clear
            )
            .overlay(alignment: .leading) {
                if configuration.isPressed || selected {
                    Rectangle()
                        .fill(Xorvo.accent)
                        .frame(width: Xorvo.pressEdge)
                }
            }
            .onHover { hovered = $0 }
    }
}

// MARK: - Popover Views (400 × 486 pt Continuous Canvas)

private struct FerryPopoverRoot: View {
    @ObservedObject var model: FerryBarModel

    var body: some View {
        VStack(spacing: 0) {
            if model.notificationAuthStatus == .denied {
                HStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Xorvo.ember)
                    Text("Notifications are disabled for Ferry")
                        .font(.system(size: 12))
                        .foregroundStyle(Xorvo.ink)
                    Spacer()
                    Button("Enable") {
                        FerryNotificationBridge.shared.openSystemNotificationSettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Xorvo.accent)
                }
                .padding(.horizontal, Xorvo.inset)
                .padding(.vertical, 9)
                .background(Xorvo.ember.opacity(0.14))
            }

            switch model.page {
            case .main:
                FerryMainQueueView(model: model)
            case .pair:
                VStack(spacing: 0) {
                    backHeader("Add to Fleet")
                    Divider()
                    FerryPairInlineView(model: model)
                }
            case .settings:
                VStack(spacing: 0) {
                    backHeader("Settings")
                    Divider()
                    FerrySettingsInlineView(model: model)
                }
            }
        }
        .frame(width: Xorvo.width, height: Xorvo.height)
        .background(Xorvo.canvas)
        .tint(Xorvo.accent)
        .focusEffectDisabled()
    }

    private func backHeader(_ title: String) -> some View {
        HStack(spacing: 8) {
            Button {
                _ = model.navigateBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Xorvo.readInk)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Xorvo.ink)
            Spacer()
        }
        .padding(.horizontal, 15)
        .frame(height: 54)
    }
}

private struct FerryMainQueueView: View {
    @ObservedObject var model: FerryBarModel

    private var headingTitle: String {
        guard model.isDaemonRunning, let snap = model.snapshot else { return "Offline" }
        return snap.fleetName ?? snap.name
    }

    private var headingCount: Int {
        guard let snap = model.snapshot else { return 0 }
        let pending = snap.pendingJoinRequests.count + snap.pendingOffers.count
        return pending > 0 ? pending : snap.recentReceived.count
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !model.isDaemonRunning {
                offlineBody
            } else if let snap = model.snapshot {
                let isEmpty = snap.pendingJoinRequests.isEmpty
                    && snap.pendingOffers.isEmpty
                    && snap.activeTransfers.isEmpty
                    && snap.hubQueuedBundles.isEmpty
                    && snap.recentReceived.isEmpty
                if isEmpty {
                    emptyBody(snap)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(snap.pendingJoinRequests) { req in
                                joinRequestRow(req, fleetName: snap.fleetName ?? "My Fleet")
                            }
                            ForEach(snap.pendingOffers) { offer in
                                pendingOfferRow(offer)
                            }
                            ForEach(snap.activeTransfers) { transfer in
                                activeTransferRow(transfer)
                            }
                            if !snap.hubQueuedBundles.isEmpty {
                                hubBufferSection(snap)
                            }
                            ForEach(snap.recentReceived.prefix(15)) { item in
                                receivedRow(item)
                            }
                        }
                        .padding(.bottom, 8)
                    }
                }
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text("FERRY")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(2)
                    .foregroundStyle(Xorvo.muted)
                    .frame(height: 15)
                HStack(spacing: 7) {
                    Text(headingTitle)
                        .font(.system(size: 35, weight: .light))
                        .tracking(-1.4)
                        .foregroundStyle(Xorvo.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if headingCount > 0 {
                        Text("\(headingCount)")
                            .font(.system(size: 16, weight: .medium).monospacedDigit())
                            .foregroundStyle(Xorvo.accent)
                            .baselineOffset(15)
                            .fixedSize()
                    }
                }
                .frame(height: 42)
            }
            Spacer(minLength: 4)
            headerIcon("qrcode", "Add to Fleet (QR & PIN)") {
                model.openPairPage()
            }
            headerIcon("folder", "Open Inbox") {
                model.openInbox()
            }
            Menu {
                Button("Add to Fleet (QR & PIN)…") { model.openPairPage() }
                Button("Open Inbox") { model.openInbox() }
                Divider()
                Button("Settings…") { model.page = .settings }
                Divider()
                Button("Quit Ferry") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16))
                    .foregroundStyle(Xorvo.readInk)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Ferry options")
        }
        .padding(.leading, Xorvo.inset)
        .padding(.trailing, 16)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    private func headerIcon(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(Xorvo.readInk)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tip)
    }

    private func hubBufferSection(_ snap: DaemonStateSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("HUB BUFFER · \(snap.hubQueuedCount) WAITING")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(Xorvo.accent)
                Spacer()
                Text(formatBytes(snap.hubQueuedBytes))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Xorvo.muted)
            }
            ForEach(snap.hubQueuedBundles.prefix(5)) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(item.senderName) → \(item.targetName)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Xorvo.ink)
                        .lineLimit(1)
                    Text("· \(item.summary)")
                        .font(.system(size: 12))
                        .foregroundStyle(Xorvo.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Text(relativeAge(item.createdAt))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Xorvo.muted)
                }
            }
        }
        .padding(.horizontal, Xorvo.inset)
        .padding(.vertical, 10)
        .background(Xorvo.panel)
    }

    private func joinRequestRow(_ req: PendingJoinSummary, fleetName: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Fleet Join")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Xorvo.accent)
                Text("· \(req.platform.capitalized)")
                    .font(.system(size: 12))
                    .foregroundStyle(Xorvo.muted)
                Spacer()
                Text("Code \(req.safetyCode)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Xorvo.accent)
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Xorvo.accent)
                    .frame(width: Xorvo.marker, height: Xorvo.marker)
                    .offset(x: -11)
            }

            Text("\(req.name) wants to join \"\(fleetName)\"")
                .font(.system(size: 17))
                .tracking(-0.35)
                .foregroundStyle(Xorvo.ink)
                .lineLimit(2)

            HStack(spacing: 12) {
                Button {
                    model.respondJoinRequest(req.requestID, approve: true)
                } label: {
                    Text("Approve")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Xorvo.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                Button("Decline") {
                    model.respondJoinRequest(req.requestID, approve: false)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Xorvo.muted)

                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, Xorvo.inset)
        .padding(.vertical, 12)
    }

    private func pendingOfferRow(_ offer: PendingOfferSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(offer.senderName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Xorvo.accent)
                Text("· → \(offer.destination)")
                    .font(.system(size: 12))
                    .foregroundStyle(Xorvo.muted)
                Spacer()
                Text(formatBytes(offer.totalBytes))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Xorvo.muted)
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Xorvo.accent)
                    .frame(width: Xorvo.marker, height: Xorvo.marker)
                    .offset(x: -11)
            }

            Text(offer.summary)
                .font(.system(size: 17))
                .tracking(-0.35)
                .foregroundStyle(Xorvo.ink)
                .lineLimit(2)

            HStack(spacing: 10) {
                Button {
                    model.respondOffer(offer.transferID, decision: .acceptAndTrust)
                } label: {
                    Text("Accept & Trust")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Xorvo.onAccent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                Button {
                    model.respondOffer(offer.transferID, decision: .accept)
                } label: {
                    Text("Accept Once")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Xorvo.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Xorvo.track, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                Button("Decline") {
                    model.respondOffer(offer.transferID, decision: .decline)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Xorvo.muted)

                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, Xorvo.inset)
        .padding(.vertical, 12)
    }

    private func activeTransferRow(_ transfer: ActiveTransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Receiving")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Xorvo.accent)
                Text("· \(transfer.senderName)")
                    .font(.system(size: 12))
                    .foregroundStyle(Xorvo.muted)
                Spacer()
                if let speed = transfer.speedText {
                    Text(speed)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Xorvo.muted)
                }
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Xorvo.accent)
                    .frame(width: Xorvo.marker, height: Xorvo.marker)
                    .offset(x: -11)
            }

            HStack(spacing: 6) {
                Text(transfer.totalItems > 1
                     ? "\(transfer.currentFile) (\(transfer.itemIndex + 1)/\(transfer.totalItems))"
                     : transfer.currentFile)
                    .font(.system(size: 17))
                    .tracking(-0.35)
                    .foregroundStyle(Xorvo.ink)
                    .lineLimit(1)
                Spacer()
                Text("\(transfer.percentInt)%")
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(Xorvo.readInk)
            }

            // Razor-thin 2 pt Xorvo progress bar
            Rectangle()
                .fill(Xorvo.track)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Rectangle()
                            .fill(Xorvo.accent)
                            .frame(width: proxy.size.width * CGFloat(transfer.fraction))
                    }
                }
                .frame(height: Xorvo.progressHeight)
                .padding(.top, 5)
        }
        .padding(.horizontal, Xorvo.inset)
        .padding(.vertical, 12)
    }

    private func receivedRow(_ item: RecentReceived) -> some View {
        Button {
            if let path = item.path {
                model.revealInFinder(path)
            } else {
                model.openInbox()
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.senderName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Xorvo.muted)
                    Text("· \(formatBytes(item.size))")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Xorvo.muted)
                    Spacer()
                    Text(relativeAge(item.timestamp))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Xorvo.muted)
                }
                HStack(spacing: 5) {
                    Text(item.title)
                        .font(.system(size: 17))
                        .tracking(-0.35)
                        .foregroundStyle(Xorvo.readInk)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if item.path != nil {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Xorvo.muted)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, Xorvo.inset)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(XorvoRowButtonStyle())
    }

    private func emptyBody(_ snap: DaemonStateSnapshot) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "paperplane")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Xorvo.accent)
            Text("Ready to receive")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Xorvo.ink)
            let ip = snap.localIPs.first ?? "port \(snap.port)"
            Text("Listening on \(ip):\(snap.port) · \(snap.policy.label)")
                .font(.system(size: 12))
                .foregroundStyle(Xorvo.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var offlineBody: some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.slash")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Xorvo.ember)
            Text("Ferry daemon is stopped")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Xorvo.ink)
            Button {
                model.startDaemon()
            } label: {
                Text("Start Daemon")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Xorvo.onAccent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Rectangle()
                    .fill(model.isDaemonRunning ? Xorvo.accent : Xorvo.ember)
                    .frame(width: 6, height: 6)
                if let snap = model.snapshot {
                    Text("\(snap.policy.label) · \(snap.localIPs.first ?? ":\(snap.port)")")
                        .lineLimit(1)
                } else {
                    Text("Stopped")
                }
            }
            Spacer()
            Button("Add to Fleet") { model.openPairPage() }
            Button("Settings") { model.page = .settings }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(Xorvo.readInk)
        .padding(.horizontal, Xorvo.inset)
        .frame(height: 49)
    }
}

private struct FerryPairInlineView: View {
    @ObservedObject var model: FerryBarModel

    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 4)
            Text("Scan from iPhone or Android, or enter the 6-digit PIN.")
                .font(.system(size: 12))
                .foregroundStyle(Xorvo.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            if let token = model.activeInvite?.fleetToken ?? model.snapshot?.fleetToken,
               let qr = renderQR(token) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 196, height: 196)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView()
                    .frame(width: 196, height: 196)
            }

            if let inv = model.activeInvite {
                VStack(spacing: 3) {
                    Text("6-DIGIT LAN PIN")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(Xorvo.muted)
                    Text("\(inv.pin.prefix(3))  \(inv.pin.suffix(3))")
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .foregroundStyle(Xorvo.accent)
                }
            }

            HStack(spacing: 10) {
                if let token = model.activeInvite?.fleetToken ?? model.snapshot?.fleetToken {
                    Button {
                        model.copyPairLink(token)
                    } label: {
                        Text(model.copiedToast ?? "Copy Invite Link")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Xorvo.onAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    model.openInvite(minutes: 5)
                } label: {
                    Text("Refresh PIN")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Xorvo.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Xorvo.track, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func renderQR(_ text: String) -> NSImage? {
        let ctx = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 196, height: 196))
    }
}

private struct FerrySettingsInlineView: View {
    @ObservedObject var model: FerryBarModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let snap = model.snapshot {
                    // Fleet settings
                    VStack(alignment: .leading, spacing: 10) {
                        Text("FLEET")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(Xorvo.muted)
                        if snap.fleetID != nil {
                            HStack {
                                Text(snap.fleetName ?? "My Fleet")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Xorvo.ink)
                                Spacer()
                                if let fid = snap.fleetID {
                                    Text(String(fid.prefix(8)))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(Xorvo.muted)
                                }
                            }
                            Toggle("Visible on LAN & Tailscale (allow join requests)", isOn: Binding(
                                get: { snap.fleetVisible },
                                set: { model.updateFleetConfig(fleetVisible: $0) }
                            ))
                            .toggleStyle(.switch)
                            .font(.system(size: 13))
                            .foregroundStyle(Xorvo.readInk)

                            Toggle("This Mac can approve join requests", isOn: Binding(
                                get: { snap.canApproveJoins },
                                set: { model.updateFleetConfig(canApproveJoins: $0) }
                            ))
                            .toggleStyle(.switch)
                            .font(.system(size: 13))
                            .foregroundStyle(Xorvo.readInk)

                            Toggle("Act as Fleet Hub (buffer offline transfers · 10 GiB / 7d)", isOn: Binding(
                                get: { snap.fleetHub },
                                set: { model.updateFleetConfig(fleetHub: $0) }
                            ))
                            .toggleStyle(.switch)
                            .font(.system(size: 13))
                            .foregroundStyle(Xorvo.readInk)
                        } else {
                            Button {
                                model.updateFleetConfig(
                                    fleetName: "\(snap.name)'s Fleet",
                                    fleetVisible: true,
                                    canApproveJoins: true,
                                    createIfMissing: true
                                )
                            } label: {
                                Text("Create Fleet")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Xorvo.onAccent)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Divider()

                    // Receive Policy
                    VStack(alignment: .leading, spacing: 8) {
                        Text("RECEIVE POLICY")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(Xorvo.muted)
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
                            .font(.system(size: 12))
                            .foregroundStyle(Xorvo.muted)
                    }

                    Divider()

                    // Notifications
                    VStack(alignment: .leading, spacing: 8) {
                        Text("NOTIFICATIONS")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(Xorvo.muted)
                        HStack {
                            Text(authLabel(model.notificationAuthStatus))
                                .font(.system(size: 13))
                                .foregroundStyle(model.notificationAuthStatus == .authorized ? Xorvo.accent : Xorvo.ember)
                            Spacer()
                            Button("System Settings…") {
                                FerryNotificationBridge.shared.openSystemNotificationSettings()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Xorvo.readInk)
                        }
                    }

                    Divider()

                    // Network
                    VStack(alignment: .leading, spacing: 6) {
                        Text("ENDPOINTS")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(Xorvo.muted)
                        ForEach(snap.localIPs, id: \.self) { ip in
                            Text("\(ip):\(snap.port)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Xorvo.readInk)
                        }
                    }
                }

                Divider()

                // Updates
                VStack(alignment: .leading, spacing: 8) {
                    Text("UPDATES")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(Xorvo.muted)
                    HStack {
                        updateStatusLabel
                        Spacer()
                        switch model.updateState {
                        case .checking, .installing:
                            ProgressView().controlSize(.small)
                        case .available(let release):
                            Button("Update to v\(release.version)") {
                                model.installUpdate(release)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Xorvo.onAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Xorvo.accent, in: RoundedRectangle(cornerRadius: 6))
                        default:
                            Button("Check for Updates") {
                                model.checkForUpdates()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Xorvo.readInk)
                        }
                    }
                }

                Divider()

                HStack {
                    Button("Quit Ferry") {
                        NSApp.terminate(nil)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Xorvo.ember)
                    Spacer()
                }
            }
            .padding(Xorvo.inset)
        }
    }

    @ViewBuilder
    private var updateStatusLabel: some View {
        switch model.updateState {
        case .idle:
            Text("Version \(model.currentVersion)")
                .font(.system(size: 13))
                .foregroundStyle(Xorvo.readInk)
        case .checking:
            Text("Checking GitHub Releases…")
                .font(.system(size: 13))
                .foregroundStyle(Xorvo.muted)
        case .upToDate(let v):
            Text("v\(v) is up to date")
                .font(.system(size: 13))
                .foregroundStyle(Xorvo.accent)
        case .available(let rel):
            Text("v\(rel.version) available")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Xorvo.accent)
        case .installing(let stage):
            Text(stage)
                .font(.system(size: 13))
                .foregroundStyle(Xorvo.accent)
        case .failed(let msg):
            Text(msg)
                .font(.system(size: 12))
                .foregroundStyle(Xorvo.ember)
                .lineLimit(2)
        }
    }

    private func policyDescription(_ p: DaemonPolicy) -> String {
        switch p {
        case .ask: return "Your Fleet auto-accepts. Other nearby devices ask first."
        case .fleetOnly: return "Only Fleet devices can send to this Mac."
        case .open: return "Any Ferry device on LAN or Tailscale can send."
        }
    }

    private func authLabel(_ st: UNAuthorizationStatus) -> String {
        switch st {
        case .authorized: return "Enabled (native banners + inline actions)"
        case .provisional: return "Provisional"
        case .denied: return "Disabled in System Settings"
        default: return "Not yet authorized"
        }
    }
}

private func formatBytes(_ n: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

private func relativeAge(_ unixSec: UInt64) -> String {
    let diff = max(0, Int(Date().timeIntervalSince1970) - Int(unixSec))
    if diff < 60 { return "now" }
    if diff < 3600 { return "\(diff / 60)m" }
    if diff < 86400 { return "\(diff / 3600)h" }
    return "\(diff / 86400)d"
}
