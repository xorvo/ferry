import CryptoKit
import Foundation
import Network
import UIKit

/// Foreground HTTPS/TLS 1.3 receiver implementing Ferry v0.2 over NWListener + Bonjour.
@MainActor
public final class FerryServer: ObservableObject {
    @Published public private(set) var isRunning = false
    @Published public private(set) var port: UInt16 = FerryConstants.defaultPort
    @Published public private(set) var certFP: String = ""
    @Published public private(set) var localIPs: [String] = []
    @Published public private(set) var activeInvitePin: String?
    @Published public private(set) var inviteExpiresAt: Date?
    @Published public private(set) var statusMessage: String = "Stopped"
    @Published public private(set) var lastError: String?
    @Published public private(set) var pendingOffers: [PendingIncomingOffer] = []
    @Published public private(set) var pendingJoinRequests: [PendingJoinRequest] = []
    @Published public private(set) var incomingTransfer: IncomingProgress?
    @Published public private(set) var lastArrival: ReceivedRecord?

    private let store: FerryStore
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.xorvo.ferry.server", qos: .userInitiated)
    private let engine = ServerEngine()
    private var sweepTimer: Timer?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var pendingBackgroundStop = false
    private var isPullingFromHubs = false

    public init(store: FerryStore = .shared) {
        self.store = store
    }

    public func start() {
        guard listener == nil else { return }
        lastError = nil
        store.sweepExpiredTemporary()

        do {
            let tlsID = try X509IdentityManager.loadOrCreate(deviceID: store.deviceID)
            self.certFP = tlsID.certFP
            engine.configure(
                store: store,
                certFP: tlsID.certFP,
                onPendingChanged: { [weak self] offers in
                    Task { @MainActor [weak self] in
                        self?.pendingOffers = offers
                    }
                },
                onPendingJoinsChanged: { [weak self] joins in
                    Task { @MainActor [weak self] in
                        self?.pendingJoinRequests = joins
                    }
                },
                onIncomingProgress: { [weak self] prog in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.incomingTransfer = prog
                        if prog == nil && self.pendingBackgroundStop {
                            self.pendingBackgroundStop = false
                            self.stop()
                            self.endBackgroundGrace()
                        }
                    }
                },
                onArrival: { [weak self] rec in
                    Task { @MainActor [weak self] in
                        self?.lastArrival = rec
                    }
                }
            )

            let tlsOptions = NWProtocolTLS.Options()
            if let secID = sec_identity_create(tlsID.identity) {
                sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secID)
            }
            sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true

            let listenPort = NWEndpoint.Port(rawValue: store.port) ?? NWEndpoint.Port(rawValue: 7337)!
            let listener = try NWListener(using: params, on: listenPort)

            listener.service = makeBonjourService(inviting: false)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.port = listener.port?.rawValue ?? self.store.port
                        self.localIPs = Self.enumerateLocalIPv4()
                        self.statusMessage = "Listening on port \(self.port)"
                        self.lastError = nil
                        UIApplication.shared.isIdleTimerDisabled = true
                    case .failed(let err):
                        self.isRunning = false
                        self.lastError = err.localizedDescription
                        self.statusMessage = "Failed"
                        self.stop()
                    case .cancelled:
                        self.isRunning = false
                        self.statusMessage = "Stopped"
                        UIApplication.shared.isIdleTimerDisabled = false
                    default:
                        break
                    }
                }
            }
            let engine = self.engine
            let q = self.queue
            listener.newConnectionHandler = { conn in
                engine.handleConnection(conn, queue: q)
            }
            listener.start(queue: queue)
            self.listener = listener

            sweepTimer?.invalidate()
            sweepTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.store.sweepExpiredTemporary()
                    self?.refreshInviteExpiry()
                }
            }
        } catch {
            self.lastError = error.localizedDescription
            self.statusMessage = "Failed to start"
        }
    }

    public func prepareForForeground() {
        pendingBackgroundStop = false
        endBackgroundGrace()
        start()
    }

    public func prepareForBackground() {
        if incomingTransfer != nil {
            pendingBackgroundStop = true
            beginBackgroundGrace()
        } else {
            stop()
        }
    }

    private func beginBackgroundGrace() {
        guard bgTaskID == .invalid else { return }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "FerryReceiveGrace") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingBackgroundStop = false
                self.stop()
                self.endBackgroundGrace()
            }
        }
    }

    private func endBackgroundGrace() {
        guard bgTaskID != .invalid else { return }
        let id = bgTaskID
        bgTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    /// Automatically pulls any pending buffered transfers addressed to this iPhone from online Fleet Hubs.
    public func pullPendingFromHubs(_ hubs: [FerryPeer]) {
        guard !isPullingFromHubs, let fk = store.fleetKey else { return }
        let targetHubs = hubs.filter { $0.online && $0.fleetVerified && $0.canBuffer }
        guard !targetHubs.isEmpty else { return }
        isPullingFromHubs = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isPullingFromHubs = false }
            for hub in targetHubs {
                await self.pullFromSingleHub(hub, fleetKey: fk)
            }
        }
    }

    private func pullFromSingleHub(_ hub: FerryPeer, fleetKey: FleetKey) async {
        let client = FerryClient(
            host: hub.host,
            port: hub.port,
            deviceID: store.deviceID,
            fleetKey: fleetKey,
            timeout: 120,
            resourceTimeout: 3600
        )
        guard let pending = try? await client.getHubPending(), !pending.bundles.isEmpty else {
            return
        }
        let fm = FileManager.default
        for bundle in pending.bundles {
            let isTemp = bundle.destination.isTemporary
            let destDir = isTemp ? FerryStore.temporaryDirectory : FerryStore.inboxDirectory
            let subdirName = isTemp ? "Temporary" : "Inbox"
            var expiresAt: UInt64?
            if case .temporary(let lt) = bundle.destination {
                expiresAt = UInt64(Date().timeIntervalSince1970) + lt.seconds
            }
            let senderLabel = "\(bundle.senderName) (via \(pending.hubName))"

            switch bundle.kind {
            case .text:
                if let text = bundle.text {
                    UIPasteboard.general.string = text
                    var relPath: String?
                    if bundle.save == true {
                        let fmt = DateFormatter()
                        fmt.dateFormat = "yyyyMMdd-HHmmss"
                        let baseName = "Note-\(fmt.string(from: Date())).txt"
                        let finalURL = Self.dedupURL(in: destDir, requested: baseName)
                        if (try? Data(text.utf8).write(to: finalURL, options: .atomic)) != nil {
                            relPath = "\(subdirName)/\(finalURL.lastPathComponent)"
                        }
                    }
                    let rec = ReceivedRecord(
                        id: FerryCrypto.randomHex(8),
                        timestamp: Date(),
                        senderName: senderLabel,
                        kind: "text",
                        title: String(text.split(separator: "\n").first ?? Substring(text.prefix(60))),
                        relativePath: relPath,
                        textContent: text,
                        size: bundle.totalBytes,
                        isTemporary: isTemp,
                        expiresAt: expiresAt
                    )
                    store.addReceived(rec)
                    lastArrival = rec
                }
                try? await client.ackHubBundle(bundleID: bundle.bundleID)

            case .files:
                var ok = true
                var downloaded: [(name: String, tmpURL: URL, size: UInt64)] = []
                var doneBytes: Int64 = 0
                for (idx, item) in bundle.items.enumerated() {
                    incomingTransfer = IncomingProgress(
                        senderName: senderLabel,
                        currentFile: item.path,
                        bytesReceived: doneBytes,
                        totalBytes: Int64(max(1, bundle.totalBytes)),
                        bytesPerSecond: 0,
                        itemIndex: idx,
                        totalItems: bundle.items.count
                    )
                    let tmp = fm.temporaryDirectory.appendingPathComponent("ferry-hub-\(UUID().uuidString)-\(idx)")
                    do {
                        let sz = try await client.downloadHubItem(
                            bundleID: bundle.bundleID,
                            index: item.index,
                            expectedSHA256: item.sha256,
                            to: tmp
                        )
                        doneBytes += Int64(sz)
                        downloaded.append((item.path, tmp, sz))
                    } catch {
                        ok = false
                        break
                    }
                }
                incomingTransfer = nil
                guard ok else {
                    for d in downloaded { try? fm.removeItem(at: d.tmpURL) }
                    continue
                }
                var lastRec: ReceivedRecord?
                for d in downloaded {
                    let finalURL = Self.dedupURL(in: destDir, requested: d.name)
                    if (try? fm.moveItem(at: d.tmpURL, to: finalURL)) != nil {
                        let rec = ReceivedRecord(
                            id: FerryCrypto.randomHex(8),
                            timestamp: Date(),
                            senderName: senderLabel,
                            kind: "file",
                            title: finalURL.lastPathComponent,
                            relativePath: "\(subdirName)/\(finalURL.lastPathComponent)",
                            textContent: nil,
                            size: d.size,
                            isTemporary: isTemp,
                            expiresAt: expiresAt
                        )
                        store.addReceived(rec)
                        lastRec = rec
                    } else {
                        try? fm.removeItem(at: d.tmpURL)
                    }
                }
                if let lastRec { lastArrival = lastRec }
                try? await client.ackHubBundle(bundleID: bundle.bundleID)

            case .folder:
                let rootName = bundle.rootName ?? "Folder"
                let stagingDir = destDir.appendingPathComponent(".ferry-hub-dir-\(bundle.bundleID)", isDirectory: true)
                try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                for empty in bundle.emptyDirs ?? [] where FerryValidation.isValidRelPath(empty) {
                    try? fm.createDirectory(at: stagingDir.appendingPathComponent(empty, isDirectory: true), withIntermediateDirectories: true)
                }
                var ok = true
                var doneBytes: Int64 = 0
                for (idx, item) in bundle.items.enumerated() {
                    guard FerryValidation.isValidRelPath(item.path) else { ok = false; break }
                    incomingTransfer = IncomingProgress(
                        senderName: senderLabel,
                        currentFile: item.path,
                        bytesReceived: doneBytes,
                        totalBytes: Int64(max(1, bundle.totalBytes)),
                        bytesPerSecond: 0,
                        itemIndex: idx,
                        totalItems: bundle.items.count
                    )
                    let target = stagingDir.appendingPathComponent(item.path)
                    try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    do {
                        let sz = try await client.downloadHubItem(
                            bundleID: bundle.bundleID,
                            index: item.index,
                            expectedSHA256: item.sha256,
                            to: target
                        )
                        doneBytes += Int64(sz)
                    } catch {
                        ok = false
                        break
                    }
                }
                incomingTransfer = nil
                guard ok else {
                    try? fm.removeItem(at: stagingDir)
                    continue
                }
                let finalRoot = Self.dedupFolderURL(in: destDir, rootName: rootName)
                if (try? fm.moveItem(at: stagingDir, to: finalRoot)) != nil {
                    let rec = ReceivedRecord(
                        id: FerryCrypto.randomHex(8),
                        timestamp: Date(),
                        senderName: senderLabel,
                        kind: "folder",
                        title: "\(finalRoot.lastPathComponent)/ (\(bundle.items.count) files)",
                        relativePath: "\(subdirName)/\(finalRoot.lastPathComponent)",
                        textContent: nil,
                        size: bundle.totalBytes,
                        isTemporary: isTemp,
                        expiresAt: expiresAt
                    )
                    store.addReceived(rec)
                    lastArrival = rec
                    try? await client.ackHubBundle(bundleID: bundle.bundleID)
                } else {
                    try? fm.removeItem(at: stagingDir)
                }
            }
        }
    }

    private static func dedupURL(in dir: URL, requested: String) -> URL {
        let fm = FileManager.default
        for attempt in 0..<10_000 {
            let name = FerryValidation.dedupName(requested, attempt: attempt)
            let url = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { return url }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)-\(requested)")
    }

    private static func dedupFolderURL(in dir: URL, rootName: String) -> URL {
        let fm = FileManager.default
        for attempt in 0..<10_000 {
            let name = attempt == 0 ? rootName : "\(rootName) (\(attempt + 1))"
            let url = dir.appendingPathComponent(name, isDirectory: true)
            if !fm.fileExists(atPath: url.path) { return url }
        }
        return dir.appendingPathComponent("\(rootName)-\(UUID().uuidString)", isDirectory: true)
    }

    public func stop() {
        sweepTimer?.invalidate()
        sweepTimer = nil
        listener?.cancel()
        listener = nil
        engine.closeAllConnections()
        isRunning = false
        statusMessage = "Stopped"
        UIApplication.shared.isIdleTimerDisabled = false
    }

    public func refreshBonjour() {
        listener?.service = makeBonjourService(inviting: activeInvitePin != nil)
    }

    public func openInvite(minutes: Int = 5) {
        guard store.ensureFleetKey() != nil else { return }
        let ttl = TimeInterval(max(1, min(30, minutes)) * 60)
        let pin = engine.openInvite(ttl: ttl)
        activeInvitePin = pin
        inviteExpiresAt = Date().addingTimeInterval(ttl)
        refreshBonjour()
    }

    public func respondToOffer(id: String, decision: OfferDecision) {
        engine.resolvePendingOffer(transferID: id, decision: decision)
        if decision == .acceptAndTrust {
            refreshBonjour()
        }
    }

    public func respondToJoinRequest(id: String, approve: Bool) {
        engine.resolvePendingJoin(requestID: id, approve: approve)
    }

    public func closeInvite() {
        engine.closeInvite()
        activeInvitePin = nil
        inviteExpiresAt = nil
        refreshBonjour()
    }

    private func refreshInviteExpiry() {
        if let exp = inviteExpiresAt, exp <= Date() {
            closeInvite()
        }
    }

    private func makeBonjourService(inviting: Bool) -> NWListener.Service {
        let safe = String(store.deviceName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(20))
        let shortID = String(store.deviceID.prefix(6))
        let instance = safe.isEmpty ? "ferry-\(shortID)" : "\(safe)-\(shortID)"
        var txt = NWTXTRecord()
        txt["v"] = "2"
        txt["id"] = store.deviceID
        txt["name"] = store.deviceName
        txt["platform"] = "ios"
        txt["p"] = store.policy.rawValue
        if let tsIP = Self.enumerateLocalIPv4().first(where: { FerryValidation.isTailscaleIP($0) }) {
            txt["ts"] = tsIP
        }
        if let fk = store.fleetKey, store.fleetVisible {
            txt["fleet"] = fk.fleetIDPrefix
            txt["fn"] = store.effectiveFleetName
            if store.canApproveJoins {
                txt["ap"] = "1"
            }
        }
        if inviting {
            txt["inv"] = "1"
        }
        return NWListener.Service(name: instance, type: FerryConstants.bonjourType, txtRecord: txt)
    }

    public nonisolated static func enumerateLocalIPv4() -> [String] {
        FerryNet.localIPv4Addresses()
    }
}

// MARK: - Thread-safe HTTP/1.1 Server Engine

private final class ServerEngine {
    private let lock = NSLock()
    private weak var store: FerryStore?
    private var certFP: String = ""
    private var onPendingChanged: (([PendingIncomingOffer]) -> Void)?
    private var onPendingJoinsChanged: (([PendingJoinRequest]) -> Void)?
    private var onIncomingProgress: ((IncomingProgress?) -> Void)?
    private var onArrival: ((ReceivedRecord) -> Void)?

    private struct StagedSlot {
        let requested: String
        let expectedSize: UInt64
        var stagedURL: URL?
        var sha256: String?
    }

    private struct ActiveTransfer {
        let uploadToken: String
        let senderName: String
        let destination: FerryDestination
        let kind: OfferKind
        let rootName: String?
        let destDir: URL
        let stagingDir: URL?
        var slots: [StagedSlot]
        let totalBytes: UInt64
        var completedBytes: UInt64
        let created: Date
    }

    private enum PendingOfferState {
        case pending
        case accepted(uploadToken: String, fleetToken: String?)
        case completed(clipboard: Bool, savedAs: String?, fleetToken: String?)
        case rejected
    }

    private struct PendingOfferEntry {
        let statusToken: String
        let senderDeviceID: String
        let offer: OfferRequest
        let summary: String
        let totalBytes: UInt64
        let createdAt: Date
        let expiresAt: Date
        var state: PendingOfferState
    }

    private struct JoinSession {
        let shared: Data
        let salt: Data
        let created: Date
    }

    private struct ActiveInvite {
        let pin: String
        let expiresAt: Date
        var failures: Int = 0
        var sessions: [String: JoinSession] = [:]
    }

    private enum PendingJoinState {
        case pending
        case approved(serverPub: String, salt: String, nonce: String, ciphertext: String)
        case rejected
    }

    private struct PendingJoinEntry {
        let statusToken: String
        let deviceID: String
        let name: String
        let platform: String
        let clientPub: Data
        let safetyCode: String
        let createdAt: Date
        let expiresAt: Date
        var state: PendingJoinState
    }

    private var transfers: [String: ActiveTransfer] = [:]
    private var pendingOffers: [String: PendingOfferEntry] = [:]
    private var pendingJoins: [String: PendingJoinEntry] = [:]
    private var activeReaders: [ObjectIdentifier: ConnectionReader] = [:]
    private var invite: ActiveInvite?

    func configure(
        store: FerryStore,
        certFP: String,
        onPendingChanged: @escaping ([PendingIncomingOffer]) -> Void,
        onPendingJoinsChanged: @escaping ([PendingJoinRequest]) -> Void,
        onIncomingProgress: @escaping (IncomingProgress?) -> Void,
        onArrival: @escaping (ReceivedRecord) -> Void
    ) {
        lock.lock()
        self.store = store
        self.certFP = certFP
        self.onPendingChanged = onPendingChanged
        self.onPendingJoinsChanged = onPendingJoinsChanged
        self.onIncomingProgress = onIncomingProgress
        self.onArrival = onArrival
        lock.unlock()
    }

    func reportIncomingProgress(_ prog: IncomingProgress?) {
        lock.lock()
        let cb = onIncomingProgress
        lock.unlock()
        cb?(prog)
    }

    private func reportArrival(_ rec: ReceivedRecord) {
        lock.lock()
        let cb = onArrival
        lock.unlock()
        cb?(rec)
    }

    private func notifyPendingChangedLocked() {
        let now = Date()
        let active: [PendingIncomingOffer] = pendingOffers.compactMap { tid, entry in
            guard case .pending = entry.state, entry.expiresAt > now else { return nil }
            return PendingIncomingOffer(
                id: tid,
                senderName: entry.offer.senderName,
                senderDeviceID: entry.senderDeviceID,
                kind: entry.offer.kind,
                summary: entry.summary,
                destinationLabel: entry.offer.destination.label,
                totalBytes: entry.totalBytes,
                createdAt: entry.createdAt
            )
        }.sorted { $0.createdAt < $1.createdAt }
        let cb = onPendingChanged
        DispatchQueue.main.async {
            cb?(active)
        }
    }

    private func notifyPendingJoinsChangedLocked() {
        let now = Date()
        let active: [PendingJoinRequest] = pendingJoins.compactMap { rid, entry in
            guard case .pending = entry.state, entry.expiresAt > now else { return nil }
            return PendingJoinRequest(
                id: rid,
                deviceID: entry.deviceID,
                name: entry.name,
                platform: entry.platform,
                safetyCode: entry.safetyCode,
                createdAt: entry.createdAt
            )
        }.sorted { $0.createdAt < $1.createdAt }
        let cb = onPendingJoinsChanged
        DispatchQueue.main.async {
            cb?(active)
        }
    }

    func resolvePendingJoin(requestID: String, approve: Bool) {
        guard let store else { return }
        lock.lock()
        guard var entry = pendingJoins[requestID], case .pending = entry.state else {
            lock.unlock()
            return
        }
        if !approve {
            entry.state = .rejected
            pendingJoins[requestID] = entry
            notifyPendingJoinsChangedLocked()
            lock.unlock()
            return
        }
        let clientPubData = entry.clientPub
        let fp = certFP
        lock.unlock()

        let st = store.state
        guard let fkHex = st.fleetKeyHex,
              let _ = try? FleetKey.fromHex(fkHex),
              let clientPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientPubData),
              let salt = try? FerryCrypto.randomBytes(16) else {
            lock.lock()
            pendingJoins[requestID]?.state = .rejected
            notifyPendingJoinsChangedLocked()
            lock.unlock()
            return
        }
        let serverPriv = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? serverPriv.sharedSecretFromKeyAgreement(with: clientPub) else { return }
        let sharedData = shared.withUnsafeBytes { Data($0) }
        let aeadKey = FerryCrypto.deriveFleetApproveKey(sharedSecret: sharedData, salt: salt, serverCertFP: fp, requestID: requestID)
        let bundle = FleetBundle(
            fleetKeyHex: fkHex,
            fleetName: store.effectiveFleetName,
            fleetVisible: store.fleetVisible,
            knownPeers: collectKnownPeers(store: store)
        )
        guard let plaintext = try? JSONEncoder().encode(bundle),
              let (nonceHex, ctHex) = try? FerryCrypto.encryptFleetBundle(aeadKey: aeadKey, plaintext: plaintext, serverCertFP: fp, requestID: requestID) else {
            return
        }

        lock.lock()
        if var latest = pendingJoins[requestID], case .pending = latest.state {
            latest.state = .approved(
                serverPub: serverPriv.publicKey.rawRepresentation.hexString,
                salt: salt.hexString,
                nonce: nonceHex,
                ciphertext: ctHex
            )
            pendingJoins[requestID] = latest
            notifyPendingJoinsChangedLocked()
        }
        lock.unlock()
    }

    private func collectKnownPeers(store: FerryStore) -> [FleetPeerInfo] {
        let st = store.state
        var list: [FleetPeerInfo] = [
            FleetPeerInfo(
                deviceID: st.deviceID,
                name: st.deviceName,
                platform: "ios",
                endpoints: FerryServer.enumerateLocalIPv4().map { "\($0):\(st.port)" }
            )
        ]
        for cached in st.cachedPeers.values where cached.deviceID != st.deviceID {
            list.append(FleetPeerInfo(
                deviceID: cached.deviceID,
                name: cached.name,
                platform: cached.platform,
                endpoints: cached.endpoints
            ))
        }
        return list
    }

    func openInvite(ttl: TimeInterval) -> String {
        let pin = FerryCrypto.randomPin()
        lock.lock()
        invite = ActiveInvite(pin: pin, expiresAt: Date().addingTimeInterval(ttl))
        lock.unlock()
        return pin
    }

    func closeInvite() {
        lock.lock()
        invite = nil
        lock.unlock()
    }

    func isInviting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let inv = invite else { return false }
        if inv.expiresAt <= Date() || inv.failures >= 5 {
            invite = nil
            return false
        }
        return true
    }

    func handleConnection(_ conn: NWConnection, queue: DispatchQueue) {
        let reader = ConnectionReader(conn: conn, engine: self)
        let id = ObjectIdentifier(reader)
        lock.lock()
        activeReaders[id] = reader
        lock.unlock()
        conn.start(queue: queue)
        reader.start()
    }

    func releaseReader(_ reader: ConnectionReader) {
        let id = ObjectIdentifier(reader)
        lock.lock()
        activeReaders.removeValue(forKey: id)
        lock.unlock()
    }

    func closeAllConnections() {
        lock.lock()
        let readers = Array(activeReaders.values)
        activeReaders.removeAll()
        lock.unlock()
        for r in readers {
            r.close()
        }
    }

    // MARK: Request Dispatch

    struct HTTPResponse: Error {
        let status: Int
        let reason: String
        let body: Data

        static func json<T: Encodable>(_ status: Int, _ val: T) -> HTTPResponse {
            let data = (try? JSONEncoder().encode(val)) ?? Data("{}".utf8)
            return HTTPResponse(status: status, reason: reasonText(status), body: data)
        }

        static func error(_ status: Int, _ message: String) -> HTTPResponse {
            json(status, ErrorResponse(error: message))
        }

        private static func reasonText(_ code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 409: return "Conflict"
            case 413: return "Payload Too Large"
            default: return "Error"
            }
        }

        func serialize(keepAlive: Bool) -> Data {
            let connHeader = keepAlive ? "keep-alive" : "close"
            let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: \(connHeader)\r\n\r\n"
            var out = Data(head.utf8)
            out.append(body)
            return out
        }
    }

    enum AuthResult {
        case fleet
        case unauthenticated
        case rejected(HTTPResponse)
    }

    func checkAuth(method: String, path: String, headers: [String: String]) -> AuthResult {
        guard let store else { return .rejected(.error(500, "Store unavailable")) }
        let st = store.state
        let devID = headers["x-ferry-device-id"] ?? ""
        if !devID.isEmpty && st.blockedDevices.contains(devID) {
            return .rejected(.error(403, "Device is blocked"))
        }
        guard let fkHex = st.fleetKeyHex, let fk = try? FleetKey.fromHex(fkHex),
              let authHex = headers["x-ferry-auth"],
              let tsStr = headers["x-ferry-timestamp"], let ts = UInt64(tsStr),
              let nonce = headers["x-ferry-nonce"] else {
            return .unauthenticated
        }
        let now = UInt64(Date().timeIntervalSince1970)
        if abs(Int64(now) - Int64(ts)) > 300 {
            return .rejected(.error(401, "Clock skew too large"))
        }
        lock.lock()
        let fp = certFP
        lock.unlock()
        if fk.verifyClientAuth(
            serverCertFP: fp,
            method: method,
            path: path,
            deviceID: devID,
            timestamp: ts,
            nonce: nonce,
            authHex: authHex
        ) {
            return .fleet
        }
        return .unauthenticated
    }

    func enforcePolicy(_ auth: AuthResult) -> HTTPResponse? {
        guard let store else { return .error(500, "Store unavailable") }
        switch auth {
        case .rejected(let resp): return resp
        case .fleet: return nil
        case .unauthenticated:
            switch store.state.policy {
            case .open: return nil
            case .fleetOnly: return .error(403, "Receiver accepts fleet devices only")
            case .ask: return .error(403, "Interactive approval not enabled")
            }
        }
    }

    func handleSimpleRequest(method: String, target: String, headers: [String: String], body: Data) -> HTTPResponse {
        let parts = target.split(separator: "?", maxSplits: 1)
        let path = String(parts[0])
        let query = parts.count > 1 ? String(parts[1]) : nil

        if method == "GET" && path == "/v2/info" {
            return handleInfo(query: query)
        }
        if method == "POST" && path == "/v2/join/start" {
            guard let req = try? JSONDecoder().decode(JoinStartRequest.self, from: body) else {
                return .error(400, "Invalid JSON")
            }
            return handleJoinStart(req)
        }
        if method == "POST" && path == "/v2/join/finish" {
            guard let req = try? JSONDecoder().decode(JoinFinishRequest.self, from: body) else {
                return .error(400, "Invalid JSON")
            }
            return handleJoinFinish(req)
        }
        if method == "POST" && path == "/v2/fleet/join-request" {
            guard let req = try? JSONDecoder().decode(FleetJoinRequestPayload.self, from: body) else {
                return .error(400, "Invalid JSON")
            }
            return handleFleetJoinRequest(req)
        }
        if path.hasPrefix("/v2/fleet/join-request/") {
            let rest = path.dropFirst("/v2/fleet/join-request/".count).split(separator: "/").map(String.init)
            if method == "GET" && rest.count == 2 && rest[1] == "status" {
                return handleFleetJoinStatus(requestID: rest[0], headers: headers)
            }
            if method == "DELETE" && rest.count == 1 {
                return handleFleetJoinCancel(requestID: rest[0], headers: headers)
            }
        }

        let auth = checkAuth(method: method, path: path, headers: headers)
        if case .rejected(let resp) = auth { return resp }

        if (method == "GET" || method == "POST") && path == "/v2/fleet/peers" {
            guard case .fleet = auth, let store else {
                return .error(403, "Fleet authentication required")
            }
            if method == "POST",
               let syncReq = try? JSONDecoder().decode(FleetPeersSyncRequest.self, from: body) {
                let incomingResp = FleetPeersResponse(
                    fleetName: store.effectiveFleetName,
                    fleetVisible: store.fleetVisible,
                    peers: syncReq.peers
                )
                let senderID = headers["x-ferry-device-id"]
                store.mergeFleetPeers(incomingResp, authoritativeDeviceID: senderID)
            }
            let resp = FleetPeersResponse(
                fleetName: store.effectiveFleetName,
                fleetVisible: store.fleetVisible,
                peers: collectKnownPeers(store: store)
            )
            return .json(200, resp)
        }

        if method == "POST" && path == "/v2/offers" {
            guard let offer = try? JSONDecoder().decode(OfferRequest.self, from: body) else {
                return .error(400, "Invalid offer JSON")
            }
            guard let store else { return .error(500, "Store unavailable") }
            if case .fleet = auth {
                return handleOffer(offer, transferID: FerryCrypto.randomHex(16))
            }
            switch store.state.policy {
            case .open:
                return handleOffer(offer, transferID: FerryCrypto.randomHex(16))
            case .ask:
                let senderID = headers["x-ferry-device-id"] ?? ""
                return handlePendingOffer(offer, senderDeviceID: senderID)
            case .fleetOnly:
                return .error(403, "This device only accepts Fleet devices. Join its Fleet or switch receive policy to Ask.")
            }
        }

        if path.hasPrefix("/v2/transfers/") {
            let rest = path.dropFirst("/v2/transfers/".count).split(separator: "/").map(String.init)
            if method == "GET" && rest.count == 2 && rest[1] == "status" {
                return handleTransferStatus(transferID: rest[0], headers: headers)
            }
            if method == "POST" && rest.count == 2 && rest[1] == "commit" {
                guard let req = try? JSONDecoder().decode(CommitRequest.self, from: body) else {
                    return .error(400, "Invalid commit JSON")
                }
                return handleCommit(transferID: rest[0], headers: headers, req: req)
            }
            if method == "DELETE" && rest.count == 1 {
                return handleCancel(transferID: rest[0], headers: headers)
            }
        }
        return .error(404, "Unknown Ferry endpoint")
    }

    struct UploadPrep {
        let transferID: String
        let index: Int
        let totalItems: Int
        let senderName: String
        let filename: String
        let expectedSize: UInt64
        let baseCompletedBytes: UInt64
        let totalTransferBytes: UInt64
        let transferStart: Date
        let stagingURL: URL
    }

    func prepareItemUpload(path: String, headers: [String: String]) -> Result<UploadPrep, HTTPResponse> {
        let auth = checkAuth(method: "PUT", path: path, headers: headers)
        if case .rejected(let resp) = auth { return .failure(resp) }

        let rest = path.dropFirst("/v2/transfers/".count).split(separator: "/").map(String.init)
        guard rest.count == 3, rest[1] == "items", let idx = Int(rest[2]) else {
            return .failure(.error(400, "Invalid upload path"))
        }
        let transferID = rest[0]
        let token = headers["x-ferry-upload-token"] ?? ""

        lock.lock()
        defer { lock.unlock() }
        guard let transfer = transfers[transferID] else {
            return .failure(.error(404, "Unknown or expired transfer"))
        }
        guard FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token) else {
            return .failure(.error(403, "Invalid upload token"))
        }
        guard idx >= 0 && idx < transfer.slots.count else {
            return .failure(.error(400, "Item index out of range"))
        }
        if transfer.slots[idx].stagedURL != nil {
            return .failure(.error(409, "Item already uploaded"))
        }
        let slot = transfer.slots[idx]
        let stagingURL: URL
        if transfer.kind == .folder, let dir = transfer.stagingDir {
            stagingURL = dir.appendingPathComponent(slot.requested)
            try? FileManager.default.createDirectory(
                at: stagingURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } else {
            stagingURL = transfer.destDir.appendingPathComponent(".ferry-\(transferID)-\(idx)")
        }
        return .success(UploadPrep(
            transferID: transferID,
            index: idx,
            totalItems: transfer.slots.count,
            senderName: transfer.senderName,
            filename: slot.requested,
            expectedSize: slot.expectedSize,
            baseCompletedBytes: transfer.completedBytes,
            totalTransferBytes: transfer.totalBytes,
            transferStart: transfer.created,
            stagingURL: stagingURL
        ))
    }

    func finishItemUpload(prep: UploadPrep, sha256: String) -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        guard var transfer = transfers[prep.transferID] else {
            try? FileManager.default.removeItem(at: prep.stagingURL)
            return .error(404, "Transfer cancelled")
        }
        transfer.slots[prep.index].stagedURL = prep.stagingURL
        transfer.slots[prep.index].sha256 = sha256
        transfer.completedBytes += prep.expectedSize
        transfers[prep.transferID] = transfer
        return .json(200, ItemUploadResponse(index: prep.index, size: prep.expectedSize, sha256: sha256))
    }

    private func handleInfo(query: String?) -> HTTPResponse {
        guard let store else { return .error(500, "Store unavailable") }
        let st = store.state
        let nonce: String? = query?.split(separator: "&").compactMap { pair -> String? in
            let kv = pair.split(separator: "=", maxSplits: 1)
            return (kv.count == 2 && kv[0] == "nonce") ? String(kv[1]) : nil
        }.first

        lock.lock()
        let fp = certFP
        lock.unlock()

        let fk = st.fleetKeyHex.flatMap { try? FleetKey.fromHex($0) }
        let proof: String?
        if let fk, let nonce, !nonce.isEmpty, nonce.count <= 128 {
            proof = fk.serverProof(serverCertFP: fp, deviceID: st.deviceID, nonce: nonce)
        } else {
            proof = nil
        }

        let visible = fk != nil && store.fleetVisible
        let info = InfoResponse(
            version: FerryConstants.protocolVersion,
            deviceID: st.deviceID,
            name: st.deviceName,
            platform: "ios",
            certFP: fp,
            fleetID: (visible || proof != nil) ? fk?.fleetID : nil,
            fleetName: visible ? store.effectiveFleetName : nil,
            fleetVisible: visible,
            canApproveJoins: visible && store.canApproveJoins,
            canBuffer: false,
            ips: FerryServer.enumerateLocalIPv4(),
            folders: ["Inbox"],
            temporary: true,
            policy: st.policy,
            inviting: isInviting(),
            serverProof: proof
        )
        return .json(200, info)
    }

    private func handleFleetJoinRequest(_ req: FleetJoinRequestPayload) -> HTTPResponse {
        guard let store else { return .error(500, "Store unavailable") }
        let st = store.state
        guard let fkHex = st.fleetKeyHex, let fk = try? FleetKey.fromHex(fkHex) else {
            return .error(403, "This iPhone is not in a Fleet yet")
        }
        guard store.fleetVisible && store.canApproveJoins else {
            return .error(403, "This iPhone does not accept Fleet join requests")
        }
        if st.blockedDevices.contains(req.deviceID) {
            return .error(403, "This device is blocked")
        }
        guard let pubData = Data(hex: req.clientEphemeralPub), pubData.count == 32 else {
            return .error(400, "Invalid client ephemeral key")
        }
        let reqID = (req.requestID.count >= 8 && req.requestID.count <= 64) ? req.requestID : FerryCrypto.randomHex(16)
        let statusToken = FerryCrypto.randomHex(16)
        let code = FerryCrypto.joinSafetyCode(clientPubHex: req.clientEphemeralPub, fleetID: fk.fleetID)
        let now = Date()

        lock.lock()
        pendingJoins[reqID] = PendingJoinEntry(
            statusToken: statusToken,
            deviceID: req.deviceID,
            name: req.name,
            platform: req.platform,
            clientPub: pubData,
            safetyCode: code,
            createdAt: now,
            expiresAt: now.addingTimeInterval(120),
            state: .pending
        )
        notifyPendingJoinsChangedLocked()
        lock.unlock()

        return .json(200, FleetJoinRequestResponse(
            status: "pending",
            requestID: reqID,
            statusToken: statusToken,
            safetyCode: code,
            pollAfterMs: 500
        ))
    }

    private func handleFleetJoinStatus(requestID: String, headers: [String: String]) -> HTTPResponse {
        let token = headers["x-ferry-upload-token"] ?? ""
        let devID = headers["x-ferry-device-id"] ?? ""
        lock.lock()
        defer { lock.unlock() }
        guard var entry = pendingJoins[requestID] else {
            return .error(404, "Join request not found")
        }
        let authorized = (!token.isEmpty && FerryCrypto.constantTimeEqualHex(entry.statusToken, token))
            || (!entry.deviceID.isEmpty && entry.deviceID == devID)
        guard authorized else { return .error(403, "Not authorized") }
        if case .pending = entry.state, entry.expiresAt <= Date() {
            entry.state = .rejected
            pendingJoins[requestID] = entry
            notifyPendingJoinsChangedLocked()
        }
        let resp: FleetJoinStatusResponse
        switch entry.state {
        case .pending:
            resp = FleetJoinStatusResponse(status: "pending")
        case .approved(let sPub, let salt, let nonce, let ct):
            resp = FleetJoinStatusResponse(status: "approved", serverEphemeralPub: sPub, salt: salt, nonce: nonce, ciphertext: ct)
            pendingJoins.removeValue(forKey: requestID)
        case .rejected:
            resp = FleetJoinStatusResponse(status: "rejected")
            pendingJoins.removeValue(forKey: requestID)
        }
        return .json(200, resp)
    }

    private func handleFleetJoinCancel(requestID: String, headers: [String: String]) -> HTTPResponse {
        let token = headers["x-ferry-upload-token"] ?? ""
        let devID = headers["x-ferry-device-id"] ?? ""
        lock.lock()
        defer { lock.unlock() }
        if let entry = pendingJoins[requestID] {
            let authorized = (!token.isEmpty && FerryCrypto.constantTimeEqualHex(entry.statusToken, token))
                || (!entry.deviceID.isEmpty && entry.deviceID == devID)
            guard authorized else { return .error(403, "Not authorized") }
            pendingJoins.removeValue(forKey: requestID)
            notifyPendingJoinsChangedLocked()
        }
        return .json(200, ["status": "cancelled"])
    }

    private func summarizeOffer(_ offer: OfferRequest) -> (summary: String, totalBytes: UInt64) {
        switch offer.kind {
        case .text:
            let text = offer.text ?? ""
            let preview = String(text.split(separator: "\n").first ?? Substring(text.prefix(60)))
            let label = preview.isEmpty ? "Text (\(FerryValidation.humanBytes(UInt64(text.utf8.count))))" : "“\(preview)”"
            return (label, UInt64(text.utf8.count))
        case .files:
            let total = offer.items.reduce(UInt64(0)) { $0 + $1.size }
            if offer.items.count == 1, let first = offer.items.first {
                return ("\(first.path) (\(FerryValidation.humanBytes(total)))", total)
            } else if let first = offer.items.first {
                return ("\(first.path) + \(offer.items.count - 1) more (\(FerryValidation.humanBytes(total)))", total)
            }
            return ("Files", total)
        case .folder:
            let total = offer.items.reduce(UInt64(0)) { $0 + $1.size }
            let root = offer.rootName ?? "Folder"
            return ("\(root)/ (\(offer.items.count) files, \(FerryValidation.humanBytes(total)))", total)
        }
    }

    private func handlePendingOffer(_ offer: OfferRequest, senderDeviceID: String) -> HTTPResponse {
        switch offer.destination {
        case .folder(let name):
            guard name == "Inbox" else {
                return .error(400, "Folder '\(name)' is not available on iOS")
            }
        case .temporary:
            break
        }
        switch offer.kind {
        case .text:
            guard let text = offer.text, text.utf8.count <= FerryConstants.maxTextBytes else {
                return .error(400, "Invalid or oversized text payload")
            }
        case .files:
            guard !offer.items.isEmpty, offer.items.count <= 10_000 else {
                return .error(400, "Invalid item count")
            }
            for item in offer.items {
                guard FerryValidation.isValidFilename(item.path) else {
                    return .error(400, "Invalid filename: \(item.path)")
                }
            }
        case .folder:
            guard let rootName = offer.rootName, FerryValidation.isValidFilename(rootName) else {
                return .error(400, "Invalid folder root_name")
            }
            for empty in offer.emptyDirs {
                guard FerryValidation.isValidRelPath(empty) else {
                    return .error(400, "Invalid directory path: \(empty)")
                }
            }
            for item in offer.items {
                guard FerryValidation.isValidRelPath(item.path) else {
                    return .error(400, "Invalid relative path: \(item.path)")
                }
            }
        }

        let tid = FerryCrypto.randomHex(16)
        let statusToken = FerryCrypto.randomHex(16)
        let (summary, totalBytes) = summarizeOffer(offer)
        let now = Date()
        lock.lock()
        pendingOffers[tid] = PendingOfferEntry(
            statusToken: statusToken,
            senderDeviceID: senderDeviceID,
            offer: offer,
            summary: summary,
            totalBytes: totalBytes,
            createdAt: now,
            expiresAt: now.addingTimeInterval(120),
            state: .pending
        )
        notifyPendingChangedLocked()
        lock.unlock()

        return .json(200, OfferResponse(
            status: "pending",
            transferID: tid,
            uploadToken: nil,
            clipboard: nil,
            savedAs: nil,
            pollAfterMs: 500,
            statusToken: statusToken
        ))
    }

    func resolvePendingOffer(transferID: String, decision: OfferDecision) {
        lock.lock()
        guard var entry = pendingOffers[transferID], case .pending = entry.state else {
            lock.unlock()
            return
        }
        if decision == .decline {
            entry.state = .rejected
            pendingOffers[transferID] = entry
            notifyPendingChangedLocked()
            lock.unlock()
            return
        }
        let offer = entry.offer
        lock.unlock()

        var fleetToken: String?
        if decision == .acceptAndTrust, let store {
            fleetToken = store.ensureFleetKey()?.token
        }

        let resp = handleOffer(offer, transferID: transferID)
        let nextState: PendingOfferState
        if resp.status == 200, let parsed = try? JSONDecoder().decode(OfferResponse.self, from: resp.body) {
            if parsed.status == "accepted", let tok = parsed.uploadToken {
                nextState = .accepted(uploadToken: tok, fleetToken: fleetToken)
            } else if parsed.status == "completed" {
                nextState = .completed(clipboard: parsed.clipboard ?? false, savedAs: parsed.savedAs, fleetToken: fleetToken)
            } else {
                nextState = .rejected
            }
        } else {
            nextState = .rejected
        }

        lock.lock()
        if var cur = pendingOffers[transferID], case .pending = cur.state {
            cur.state = nextState
            pendingOffers[transferID] = cur
        }
        notifyPendingChangedLocked()
        lock.unlock()
    }

    private func handleTransferStatus(transferID: String, headers: [String: String]) -> HTTPResponse {
        let token = headers["x-ferry-upload-token"] ?? ""
        let devID = headers["x-ferry-device-id"] ?? ""
        let now = Date()

        lock.lock()
        if var entry = pendingOffers[transferID] {
            let authorized = (!token.isEmpty && FerryCrypto.constantTimeEqualHex(entry.statusToken, token))
                || (!entry.senderDeviceID.isEmpty && entry.senderDeviceID == devID)
            guard authorized else {
                lock.unlock()
                return .error(403, "Not authorized to poll this transfer")
            }
            if case .pending = entry.state, entry.expiresAt <= now {
                entry.state = .rejected
                pendingOffers[transferID] = entry
                notifyPendingChangedLocked()
            }
            let out: TransferStatusResponse
            var shouldRemove = true
            switch entry.state {
            case .pending:
                out = TransferStatusResponse(status: "pending")
                shouldRemove = false
            case .accepted(let uploadToken, let fleetToken):
                out = TransferStatusResponse(status: "accepted", uploadToken: uploadToken, fleetToken: fleetToken)
            case .completed(let clipboard, let savedAs, let fleetToken):
                out = TransferStatusResponse(status: "completed", clipboard: clipboard, savedAs: savedAs, fleetToken: fleetToken)
            case .rejected:
                out = TransferStatusResponse(status: "rejected")
            }
            if shouldRemove {
                pendingOffers.removeValue(forKey: transferID)
            }
            lock.unlock()
            return .json(200, out)
        }
        let active = transfers[transferID] != nil
        lock.unlock()
        if active {
            return .json(200, TransferStatusResponse(status: "accepted"))
        }
        return .error(404, "Transfer not found")
    }

    private func handleOffer(_ offer: OfferRequest, transferID tid: String) -> HTTPResponse {
        guard let store else { return .error(500, "Store unavailable") }
        let destDir: URL
        let isTemp: Bool
        switch offer.destination {
        case .folder(let name):
            guard name == "Inbox" else {
                return .error(400, "Folder '\(name)' is not available on iOS")
            }
            destDir = FerryStore.inboxDirectory
            isTemp = false
        case .temporary:
            destDir = FerryStore.temporaryDirectory
            isTemp = true
        }

        switch offer.kind {
        case .text:
            guard let text = offer.text, text.utf8.count <= FerryConstants.maxTextBytes else {
                return .error(400, "Invalid or oversized text payload")
            }
            DispatchQueue.main.async {
                UIPasteboard.general.string = text
            }
            var savedAs: String?
            var relPath: String?
            var expiresAt: UInt64?
            if case .temporary(let lt) = offer.destination {
                expiresAt = UInt64(Date().timeIntervalSince1970) + lt.seconds
            }
            if offer.save {
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyyMMdd-HHmmss"
                let baseName = "Note-\(fmt.string(from: Date())).txt"
                if let finalURL = try? writeDedupFile(data: Data(text.utf8), in: destDir, requested: baseName) {
                    savedAs = finalURL.lastPathComponent
                    relPath = "\(isTemp ? "Temporary" : "Inbox")/\(finalURL.lastPathComponent)"
                }
            }
            let rec = ReceivedRecord(
                id: FerryCrypto.randomHex(8),
                timestamp: Date(),
                senderName: offer.senderName,
                kind: "text",
                title: String(text.split(separator: "\n").first ?? Substring(text.prefix(60))),
                relativePath: relPath,
                textContent: text,
                size: UInt64(text.utf8.count),
                isTemporary: isTemp,
                expiresAt: expiresAt
            )
            store.addReceived(rec)
            reportArrival(rec)
            return .json(200, OfferResponse(
                status: "completed",
                transferID: nil,
                uploadToken: nil,
                clipboard: true,
                savedAs: savedAs,
                pollAfterMs: nil,
                statusToken: nil
            ))

        case .files:
            guard !offer.items.isEmpty, offer.items.count <= 10_000 else {
                return .error(400, "Invalid item count")
            }
            var slots: [StagedSlot] = []
            for item in offer.items {
                guard FerryValidation.isValidFilename(item.path) else {
                    return .error(400, "Invalid filename: \(item.path)")
                }
                slots.append(StagedSlot(requested: item.path, expectedSize: item.size, stagedURL: nil, sha256: nil))
            }
            let tok = FerryCrypto.randomHex(16)
            let totalBytes = slots.reduce(UInt64(0)) { $0 + $1.expectedSize }
            lock.lock()
            transfers[tid] = ActiveTransfer(
                uploadToken: tok,
                senderName: offer.senderName,
                destination: offer.destination,
                kind: .files,
                rootName: nil,
                destDir: destDir,
                stagingDir: nil,
                slots: slots,
                totalBytes: totalBytes,
                completedBytes: 0,
                created: Date()
            )
            lock.unlock()
            return .json(200, OfferResponse(
                status: "accepted",
                transferID: tid,
                uploadToken: tok,
                clipboard: nil,
                savedAs: nil,
                pollAfterMs: nil,
                statusToken: nil
            ))

        case .folder:
            guard let rootName = offer.rootName, FerryValidation.isValidFilename(rootName) else {
                return .error(400, "Invalid folder root_name")
            }
            let tok = FerryCrypto.randomHex(16)
            let stagingDir = destDir.appendingPathComponent(".ferry-dir-\(tid)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                for empty in offer.emptyDirs {
                    guard FerryValidation.isValidRelPath(empty) else {
                        try? FileManager.default.removeItem(at: stagingDir)
                        return .error(400, "Invalid directory path: \(empty)")
                    }
                    try FileManager.default.createDirectory(
                        at: stagingDir.appendingPathComponent(empty, isDirectory: true),
                        withIntermediateDirectories: true
                    )
                }
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                return .error(500, "Could not prepare folder staging")
            }
            var slots: [StagedSlot] = []
            for item in offer.items {
                guard FerryValidation.isValidRelPath(item.path) else {
                    try? FileManager.default.removeItem(at: stagingDir)
                    return .error(400, "Invalid relative path: \(item.path)")
                }
                slots.append(StagedSlot(requested: item.path, expectedSize: item.size, stagedURL: nil, sha256: nil))
            }
            let totalBytes = slots.reduce(UInt64(0)) { $0 + $1.expectedSize }
            lock.lock()
            transfers[tid] = ActiveTransfer(
                uploadToken: tok,
                senderName: offer.senderName,
                destination: offer.destination,
                kind: .folder,
                rootName: rootName,
                destDir: destDir,
                stagingDir: stagingDir,
                slots: slots,
                totalBytes: totalBytes,
                completedBytes: 0,
                created: Date()
            )
            lock.unlock()
            return .json(200, OfferResponse(
                status: "accepted",
                transferID: tid,
                uploadToken: tok,
                clipboard: nil,
                savedAs: nil,
                pollAfterMs: nil,
                statusToken: nil
            ))
        }
    }

    private func handleCommit(transferID: String, headers: [String: String], req: CommitRequest) -> HTTPResponse {
        guard let store else { return .error(500, "Store unavailable") }
        let token = headers["x-ferry-upload-token"] ?? ""
        lock.lock()
        guard let transfer = transfers[transferID] else {
            lock.unlock()
            return .error(404, "Unknown or expired transfer")
        }
        guard FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token) else {
            lock.unlock()
            return .error(403, "Invalid upload token")
        }
        transfers.removeValue(forKey: transferID)
        lock.unlock()

        let expectedByIdx = Dictionary(uniqueKeysWithValues: req.items.map { ($0.index, $0.sha256) })
        guard expectedByIdx.count == transfer.slots.count else {
            cleanup(transfer)
            return .error(400, "Commit item count mismatch")
        }
        for (i, slot) in transfer.slots.enumerated() {
            guard slot.stagedURL != nil, let actual = slot.sha256, expectedByIdx[i] == actual else {
                cleanup(transfer)
                return .error(400, "Item \(i) missing or SHA-256 mismatch")
            }
        }

        let isTemp = transfer.destination.isTemporary
        let subdirName = isTemp ? "Temporary" : "Inbox"
        var expiresAt: UInt64?
        if case .temporary(let lt) = transfer.destination {
            expiresAt = UInt64(Date().timeIntervalSince1970) + lt.seconds
        }

        if transfer.kind == .files {
            var saved: [SavedItem] = []
            var lastRec: ReceivedRecord?
            for slot in transfer.slots {
                guard let staged = slot.stagedURL, let sha = slot.sha256 else { continue }
                guard let finalURL = try? moveDedup(from: staged, into: transfer.destDir, requested: slot.requested) else {
                    reportIncomingProgress(nil)
                    return .error(500, "Commit failed for \(slot.requested)")
                }
                let finalName = finalURL.lastPathComponent
                saved.append(SavedItem(
                    requested: slot.requested,
                    savedAs: finalName,
                    size: slot.expectedSize,
                    sha256: sha,
                    expires: expiresAt
                ))
                let rec = ReceivedRecord(
                    id: FerryCrypto.randomHex(8),
                    timestamp: Date(),
                    senderName: transfer.senderName,
                    kind: "file",
                    title: finalName,
                    relativePath: "\(subdirName)/\(finalName)",
                    textContent: nil,
                    size: slot.expectedSize,
                    isTemporary: isTemp,
                    expiresAt: expiresAt
                )
                store.addReceived(rec)
                lastRec = rec
            }
            reportIncomingProgress(nil)
            if let lastRec { reportArrival(lastRec) }
            return .json(200, CommitResponse(status: "committed", saved: saved))
        } else if transfer.kind == .folder, let stagingDir = transfer.stagingDir, let rootName = transfer.rootName {
            guard let finalRootURL = try? moveDedupFolder(from: stagingDir, into: transfer.destDir, rootName: rootName) else {
                try? FileManager.default.removeItem(at: stagingDir)
                reportIncomingProgress(nil)
                return .error(500, "Folder commit failed")
            }
            let finalRoot = finalRootURL.lastPathComponent
            let totalSize = transfer.slots.reduce(UInt64(0)) { $0 + $1.expectedSize }
            let saved = transfer.slots.map { slot in
                SavedItem(
                    requested: "\(rootName)/\(slot.requested)",
                    savedAs: "\(finalRoot)/\(slot.requested)",
                    size: slot.expectedSize,
                    sha256: slot.sha256 ?? "",
                    expires: expiresAt
                )
            }
            let rec = ReceivedRecord(
                id: FerryCrypto.randomHex(8),
                timestamp: Date(),
                senderName: transfer.senderName,
                kind: "folder",
                title: "\(finalRoot)/ (\(transfer.slots.count) files)",
                relativePath: "\(subdirName)/\(finalRoot)",
                textContent: nil,
                size: totalSize,
                isTemporary: isTemp,
                expiresAt: expiresAt
            )
            store.addReceived(rec)
            reportIncomingProgress(nil)
            reportArrival(rec)
            return .json(200, CommitResponse(status: "committed", saved: saved))
        }

        return .error(500, "Unsupported transfer state")
    }

    private func handleCancel(transferID: String, headers: [String: String]) -> HTTPResponse {
        let token = headers["x-ferry-upload-token"] ?? ""
        lock.lock()
        guard let transfer = transfers[transferID] else {
            lock.unlock()
            return .error(404, "Transfer not found")
        }
        guard FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token) else {
            lock.unlock()
            return .error(403, "Invalid upload token")
        }
        transfers.removeValue(forKey: transferID)
        lock.unlock()
        cleanup(transfer)
        reportIncomingProgress(nil)
        return .json(200, ["status": "cancelled"])
    }

    private func cleanup(_ transfer: ActiveTransfer) {
        if let dir = transfer.stagingDir {
            try? FileManager.default.removeItem(at: dir)
        }
        for slot in transfer.slots {
            if let u = slot.stagedURL {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }

    private func handleJoinStart(_ req: JoinStartRequest) -> HTTPResponse {
        guard let cPubData = Data(hex: req.clientEphemeralPub), cPubData.count == 32,
              let cPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: cPubData) else {
            return .error(400, "Invalid client ephemeral key")
        }
        lock.lock()
        defer { lock.unlock() }
        guard var inv = invite, inv.expiresAt > Date(), inv.failures < 5 else {
            invite = nil
            return .error(403, "No active invite window")
        }
        let sPriv = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? sPriv.sharedSecretFromKeyAgreement(with: cPub),
              let salt = try? FerryCrypto.randomBytes(16) else {
            return .error(500, "Key agreement failed")
        }
        let sid = FerryCrypto.randomHex(16)
        inv.sessions[sid] = JoinSession(
            shared: shared.withUnsafeBytes { Data($0) },
            salt: salt,
            created: Date()
        )
        invite = inv
        return .json(200, JoinStartResponse(
            sessionID: sid,
            serverEphemeralPub: sPriv.publicKey.rawRepresentation.hexString,
            salt: salt.hexString
        ))
    }

    private func handleJoinFinish(_ req: JoinFinishRequest) -> HTTPResponse {
        guard let store, let fk = store.fleetKey else {
            return .error(500, "Fleet key unavailable")
        }
        lock.lock()
        defer { lock.unlock() }
        guard var inv = invite, inv.expiresAt > Date(), inv.failures < 5 else {
            invite = nil
            return .error(403, "Invite expired or locked")
        }
        guard let sess = inv.sessions.removeValue(forKey: req.sessionID) else {
            return .error(400, "Unknown join session")
        }
        guard let (macKey, aeadKey) = try? FerryCrypto.deriveJoinKeys(
            sharedSecret: sess.shared,
            pin: inv.pin,
            salt: sess.salt,
            serverCertFP: certFP,
            sessionID: req.sessionID
        ) else {
            return .error(500, "Key derivation failed")
        }
        let expected = FerryCrypto.macJoin(macKey: macKey, label: "client")
        if !FerryCrypto.constantTimeEqualHex(expected, req.clientMac) {
            inv.failures += 1
            invite = inv.failures >= 5 ? nil : inv
            return .error(403, inv.failures >= 5 ? "Wrong PIN — invite locked" : "Wrong PIN")
        }
        invite = inv
        guard let (nonceHex, ctHex) = try? FerryCrypto.encryptFleetKey(
            aeadKey: aeadKey,
            fleetKey: fk,
            serverCertFP: certFP,
            sessionID: req.sessionID
        ) else {
            return .error(500, "Encryption failed")
        }
        return .json(200, JoinFinishResponse(
            nonce: nonceHex,
            ciphertext: ctHex,
            serverMac: FerryCrypto.macJoin(macKey: macKey, label: "server"),
            fleetID: fk.fleetID
        ))
    }

    private func writeDedupFile(data: Data, in dir: URL, requested: String) throws -> URL {
        let fm = FileManager.default
        for attempt in 0..<10_000 {
            let name = FerryValidation.dedupName(requested, attempt: attempt)
            let target = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                try data.write(to: target, options: .withoutOverwriting)
                return target
            }
        }
        throw NSError(domain: "FerryStorage", code: 1)
    }

    private func moveDedup(from staged: URL, into dir: URL, requested: String) throws -> URL {
        let fm = FileManager.default
        for attempt in 0..<10_000 {
            let name = FerryValidation.dedupName(requested, attempt: attempt)
            let target = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                do {
                    try fm.moveItem(at: staged, to: target)
                    return target
                } catch {
                    if fm.fileExists(atPath: target.path) { continue }
                    throw error
                }
            }
        }
        throw NSError(domain: "FerryStorage", code: 2)
    }

    private func moveDedupFolder(from stagedDir: URL, into dir: URL, rootName: String) throws -> URL {
        let fm = FileManager.default
        for attempt in 0..<10_000 {
            let name = attempt == 0 ? rootName : "\(rootName) (\(attempt + 1))"
            let target = dir.appendingPathComponent(name, isDirectory: true)
            if !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: stagedDir, to: target)
                return target
            }
        }
        throw NSError(domain: "FerryStorage", code: 3)
    }
}

// MARK: - Streaming HTTP/1.1 Connection Reader

private final class ConnectionReader {
    private let conn: NWConnection
    private let engine: ServerEngine
    private var buffer = Data()

    private struct StreamState {
        let prep: ServerEngine.UploadPrep
        let fd: Int32
        var hasher: SHA256
        var receivedInItem: UInt64
        var remaining: UInt64
        var lastEmit: Date
        let keepAlive: Bool
    }

    private var activeStream: StreamState?
    private var pendingSimple: (method: String, target: String, headers: [String: String], contentLength: Int, keepAlive: Bool)?
    private var closed = false

    init(conn: NWConnection, engine: ServerEngine) {
        self.conn = conn
        self.engine = engine
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        readNext()
    }

    func close() {
        guard !closed else { return }
        closed = true
        abortStream()
        conn.stateUpdateHandler = nil
        conn.cancel()
        engine.releaseReader(self)
    }

    private func readNext() {
        guard !closed else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.handleIncoming(data)
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.readNext()
        }
    }

    private func abortStream() {
        if let st = activeStream {
            Darwin.close(st.fd)
            try? FileManager.default.removeItem(at: st.prep.stagingURL)
            activeStream = nil
            engine.reportIncomingProgress(nil)
        }
    }

    private func handleIncoming(_ chunk: Data) {
        if activeStream != nil {
            consumeStreamData(chunk)
            return
        }
        buffer.append(chunk)
        processBuffer()
    }

    private func consumeStreamData(_ data: Data) {
        guard var st = activeStream else { return }
        let take = min(UInt64(data.count), st.remaining)
        let slice = data.prefix(Int(take))
        if !slice.isEmpty {
            let writeOK: Bool = slice.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(st.fd, base.advanced(by: offset), raw.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            if !writeOK {
                Darwin.close(st.fd)
                try? FileManager.default.removeItem(at: st.prep.stagingURL)
                activeStream = nil
                engine.reportIncomingProgress(nil)
                sendAndMaybeClose(ServerEngine.HTTPResponse.error(500, "Disk write error"), keepAlive: false)
                return
            }
            st.hasher.update(data: slice)
            st.receivedInItem += take
            st.remaining -= take
            let now = Date()
            if now.timeIntervalSince(st.lastEmit) >= 0.08 || st.remaining == 0 {
                st.lastEmit = now
                let totalDone = st.prep.baseCompletedBytes + st.receivedInItem
                let elapsed = max(0.05, now.timeIntervalSince(st.prep.transferStart))
                engine.reportIncomingProgress(IncomingProgress(
                    senderName: st.prep.senderName,
                    currentFile: st.prep.filename,
                    bytesReceived: Int64(totalDone),
                    totalBytes: Int64(st.prep.totalTransferBytes),
                    bytesPerSecond: Double(totalDone) / elapsed,
                    itemIndex: st.prep.index,
                    totalItems: st.prep.totalItems
                ))
            }
        }
        if st.remaining == 0 {
            Darwin.fsync(st.fd)
            Darwin.close(st.fd)
            let sha = Data(st.hasher.finalize()).hexString
            let keepAlive = st.keepAlive
            let prep = st.prep
            activeStream = nil
            let resp = engine.finishItemUpload(prep: prep, sha256: sha)
            sendAndMaybeClose(resp, keepAlive: keepAlive)
            if Int(take) < data.count {
                buffer.append(data.dropFirst(Int(take)))
                processBuffer()
            }
        } else {
            activeStream = st
        }
    }

    private func processBuffer() {
        while true {
            if let pending = pendingSimple {
                guard buffer.count >= pending.contentLength else { return }
                let body = Data(buffer.prefix(pending.contentLength))
                buffer.removeFirst(pending.contentLength)
                pendingSimple = nil
                let resp = engine.handleSimpleRequest(
                    method: pending.method,
                    target: pending.target,
                    headers: pending.headers,
                    body: body
                )
                sendAndMaybeClose(resp, keepAlive: pending.keepAlive)
                continue
            }

            let sep = Data("\r\n\r\n".utf8)
            guard let range = buffer.range(of: sep) else {
                if buffer.count > 64 * 1024 {
                    sendAndMaybeClose(.error(413, "Headers too large"), keepAlive: false)
                }
                return
            }
            let headData = buffer.prefix(upTo: range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)

            guard let headStr = String(data: headData, encoding: .utf8) else {
                sendAndMaybeClose(.error(400, "Invalid HTTP headers"), keepAlive: false)
                return
            }
            let lines = headStr.components(separatedBy: "\r\n")
            guard let reqLine = lines.first else {
                sendAndMaybeClose(.error(400, "Empty request"), keepAlive: false)
                return
            }
            let reqParts = reqLine.split(separator: " ")
            guard reqParts.count >= 2 else {
                sendAndMaybeClose(.error(400, "Malformed request line"), keepAlive: false)
                return
            }
            let method = String(reqParts[0])
            let target = String(reqParts[1])
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            let contentLength = UInt64(headers["content-length"] ?? "0") ?? 0
            let keepAlive = (headers["connection"]?.lowercased() != "close")
            let path = String(target.split(separator: "?", maxSplits: 1)[0])

            if method == "PUT" && path.hasPrefix("/v2/transfers/") {
                switch engine.prepareItemUpload(path: path, headers: headers) {
                case .failure(let errResp):
                    sendAndMaybeClose(errResp, keepAlive: false)
                    return
                case .success(let prep):
                    guard contentLength == prep.expectedSize else {
                        sendAndMaybeClose(.error(400, "Content-Length mismatch"), keepAlive: false)
                        return
                    }
                    let fd = Darwin.open(prep.stagingURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
                    guard fd >= 0 else {
                        sendAndMaybeClose(.error(500, "Could not open staging file"), keepAlive: false)
                        return
                    }
                    let leftover = buffer
                    buffer.removeAll(keepingCapacity: true)
                    if contentLength == 0 {
                        Darwin.close(fd)
                        let sha = Data(SHA256().finalize()).hexString
                        let resp = engine.finishItemUpload(prep: prep, sha256: sha)
                        sendAndMaybeClose(resp, keepAlive: keepAlive)
                        if !leftover.isEmpty {
                            buffer = leftover
                            continue
                        }
                        return
                    }
                    activeStream = StreamState(
                        prep: prep,
                        fd: fd,
                        hasher: SHA256(),
                        receivedInItem: 0,
                        remaining: contentLength,
                        lastEmit: Date.distantPast,
                        keepAlive: keepAlive
                    )
                    if !leftover.isEmpty {
                        consumeStreamData(leftover)
                    }
                    return
                }
            } else {
                guard contentLength <= 1024 * 1024 else {
                    sendAndMaybeClose(.error(413, "Payload too large"), keepAlive: false)
                    return
                }
                pendingSimple = (method, target, headers, Int(contentLength), keepAlive)
            }
        }
    }

    private func sendAndMaybeClose(_ resp: ServerEngine.HTTPResponse, keepAlive: Bool) {
        let data = resp.serialize(keepAlive: keepAlive)
        conn.send(content: data, completion: .contentProcessed { [weak self] err in
            if err != nil || !keepAlive {
                self?.close()
            }
        })
    }
}
