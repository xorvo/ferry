import CryptoKit
import Foundation
import UIKit

/// Shared App Group persistent state used by both the main Ferry app and FerryShare extension.
public final class FerryStore: ObservableObject {
    public static let shared = FerryStore()

    public struct State: Codable {
        public var deviceID: String
        public var ed25519SeedHex: String
        public var deviceName: String
        public var port: UInt16
        public var policy: FerryPolicy
        public var fleetKeyHex: String?
        public var fleetName: String?
        public var fleetVisible: Bool?
        public var canApproveJoins: Bool?
        public var blockedDevices: Set<String>
        public var cachedPeers: [String: CachedPeer]
        public var manualHosts: [String] // e.g. ["100.65.53.24:7337"]
        public var received: [ReceivedRecord]
        public var lastPeerID: String?
        public var preferredDestinations: [String: FerryDestination]?
    }

    @Published public private(set) var state: State

    private let stateURL: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init() {
        let baseDir = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: FerryConstants.appGroupID)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.stateURL = baseDir.appendingPathComponent("ferry-state-v2.json")

        if let data = try? Data(contentsOf: stateURL),
           let loaded = try? decoder.decode(State.self, from: data) {
            self.state = loaded
        } else {
            let signing = Curve25519.Signing.PrivateKey()
            let pub = signing.publicKey.rawRepresentation
            let deviceID = Data(SHA256.hash(data: pub)).prefix(16).hexString
            let defaultName = Self.cleanDeviceName(UIDevice.current.name)
            self.state = State(
                deviceID: deviceID,
                ed25519SeedHex: signing.rawRepresentation.hexString,
                deviceName: defaultName,
                port: FerryConstants.defaultPort,
                policy: .ask,
                fleetKeyHex: nil,
                fleetName: nil,
                fleetVisible: true,
                canApproveJoins: true,
                blockedDevices: [],
                cachedPeers: [:],
                manualHosts: [],
                received: [],
                lastPeerID: nil,
                preferredDestinations: [:]
            )
            saveLocked()
        }
    }

    public func reload() {
        guard let data = try? Data(contentsOf: stateURL),
              let loaded = try? decoder.decode(State.self, from: data) else { return }
        DispatchQueue.main.async {
            self.state = loaded
        }
    }

    public var fleetKey: FleetKey? {
        guard let hex = state.fleetKeyHex else { return nil }
        return try? FleetKey.fromHex(hex)
    }

    public var effectiveFleetName: String {
        let raw = state.fleetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "My Fleet" : raw
    }

    public var fleetVisible: Bool { state.fleetVisible ?? true }
    public var canApproveJoins: Bool { state.canApproveJoins ?? true }

    public var deviceID: String { state.deviceID }
    public var deviceName: String { state.deviceName }
    public var port: UInt16 { state.port }
    public var policy: FerryPolicy { state.policy }

    public func setFleetKey(_ key: FleetKey?) {
        mutate {
            $0.fleetKeyHex = key?.hex
            if key == nil { $0.fleetName = nil }
        }
    }

    @discardableResult
    public func createFleet(name: String, visible: Bool = true) -> FleetKey? {
        let key = fleetKey ?? (try? FleetKey.generate())
        guard let key else { return nil }
        let clean = Self.cleanDeviceName(name)
        mutate {
            $0.fleetKeyHex = key.hex
            $0.fleetName = clean.isEmpty ? "My Fleet" : clean
            $0.fleetVisible = visible
            $0.canApproveJoins = true
        }
        return key
    }

    public func setFleetName(_ name: String) {
        let clean = Self.cleanDeviceName(name)
        guard !clean.isEmpty else { return }
        mutate { $0.fleetName = clean }
    }

    public func setFleetVisible(_ visible: Bool) {
        mutate { $0.fleetVisible = visible }
    }

    public func setCanApproveJoins(_ can: Bool) {
        mutate { $0.canApproveJoins = can }
    }

    public func adoptFleetBundle(_ bundle: FleetBundle) throws {
        let fk = try FleetKey.fromHex(bundle.fleetKeyHex)
        let now = UInt64(Date().timeIntervalSince1970)
        mutate { st in
            st.fleetKeyHex = fk.hex
            let cleanName = Self.cleanDeviceName(bundle.fleetName)
            st.fleetName = cleanName.isEmpty ? (st.fleetName ?? "My Fleet") : cleanName
            st.fleetVisible = bundle.fleetVisible
            for p in bundle.knownPeers where p.deviceID != st.deviceID && !p.endpoints.isEmpty {
                var eps = p.endpoints
                if let existing = st.cachedPeers[p.deviceID] {
                    for e in existing.endpoints where !eps.contains(e) { eps.append(e) }
                }
                st.cachedPeers[p.deviceID] = CachedPeer(
                    deviceID: p.deviceID,
                    name: p.name,
                    platform: p.platform,
                    endpoints: Array(eps.prefix(8)),
                    lastSeen: now,
                    folders: st.cachedPeers[p.deviceID]?.folders ?? ["Inbox"],
                    temporary: st.cachedPeers[p.deviceID]?.temporary ?? true
                )
            }
        }
    }

    public func mergeFleetPeers(_ resp: FleetPeersResponse, authoritativeDeviceID: String? = nil) {
        let now = UInt64(Date().timeIntervalSince1970)
        mutate { st in
            if (st.fleetName ?? "").isEmpty && !resp.fleetName.isEmpty {
                st.fleetName = resp.fleetName
            }
            for p in resp.peers where p.deviceID != st.deviceID && !p.endpoints.isEmpty {
                var eps = p.endpoints
                let isAuthoritative = (authoritativeDeviceID != nil && p.deviceID == authoritativeDeviceID)
                if !isAuthoritative, let existing = st.cachedPeers[p.deviceID] {
                    for e in existing.endpoints where !eps.contains(e) { eps.append(e) }
                }
                let clean = eps.filter { ep in
                    let host = ep.split(separator: ":").first.map(String.init) ?? ep
                    return FerryNet.isRoutablePeerHost(host)
                }.sorted { a, b in
                    let ha = a.split(separator: ":").first.map(String.init) ?? a
                    let hb = b.split(separator: ":").first.map(String.init) ?? b
                    let ta = FerryValidation.isTailscaleIP(ha)
                    let tb = FerryValidation.isTailscaleIP(hb)
                    if ta != tb { return !ta }
                    return a < b
                }
                guard !clean.isEmpty else { continue }
                st.cachedPeers[p.deviceID] = CachedPeer(
                    deviceID: p.deviceID,
                    name: p.name,
                    platform: p.platform,
                    endpoints: Array(clean.prefix(8)),
                    lastSeen: now,
                    folders: st.cachedPeers[p.deviceID]?.folders ?? ["Inbox"],
                    temporary: st.cachedPeers[p.deviceID]?.temporary ?? true
                )
            }
        }
    }

    @discardableResult
    public func ensureFleetKey() -> FleetKey? {
        if let existing = fleetKey { return existing }
        guard let created = try? FleetKey.generate() else { return nil }
        setFleetKey(created)
        return created
    }

    public func setDeviceName(_ name: String) {
        let clean = Self.cleanDeviceName(name)
        guard !clean.isEmpty else { return }
        mutate { $0.deviceName = clean }
    }

    public func setPolicy(_ policy: FerryPolicy) {
        mutate { $0.policy = policy }
    }

    public func setLastPeerID(_ id: String?) {
        mutate { $0.lastPeerID = id }
    }

    public func preferredDestination(for deviceID: String) -> FerryDestination {
        state.preferredDestinations?[deviceID] ?? .inbox
    }

    public func setPreferredDestination(_ dest: FerryDestination, for deviceID: String) {
        mutate { st in
            var map = st.preferredDestinations ?? [:]
            map[deviceID] = dest
            st.preferredDestinations = map
        }
    }

    public func addManualHost(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed.contains(":") ? trimmed : "\(trimmed):\(FerryConstants.defaultPort)"
        mutate {
            if !$0.manualHosts.contains(normalized) {
                $0.manualHosts.append(normalized)
            }
        }
    }

    public func removeManualHost(_ host: String) {
        mutate { $0.manualHosts.removeAll { $0 == host } }
    }

    public func upsertCachedPeer(
        deviceID: String,
        name: String,
        platform: String,
        endpoint: String,
        folders: [String],
        temporary: Bool
    ) {
        let now = UInt64(Date().timeIntervalSince1970)
        mutate { st in
            if var existing = st.cachedPeers[deviceID] {
                existing.name = name
                existing.platform = platform
                existing.lastSeen = now
                existing.folders = folders
                existing.temporary = temporary
                if !existing.endpoints.contains(endpoint) {
                    existing.endpoints.insert(endpoint, at: 0)
                    if existing.endpoints.count > 6 {
                        existing.endpoints = Array(existing.endpoints.prefix(6))
                    }
                }
                st.cachedPeers[deviceID] = existing
            } else {
                st.cachedPeers[deviceID] = CachedPeer(
                    deviceID: deviceID,
                    name: name,
                    platform: platform,
                    endpoints: [endpoint],
                    lastSeen: now,
                    folders: folders,
                    temporary: temporary
                )
            }
        }
    }

    public func addReceived(_ record: ReceivedRecord) {
        mutate { st in
            st.received.insert(record, at: 0)
            if st.received.count > 100 {
                st.received = Array(st.received.prefix(100))
            }
        }
    }

    public func removeReceived(id: String) {
        mutate { st in
            st.received.removeAll { $0.id == id }
        }
    }

    /// Moves a temporary received file/folder into permanent Inbox so it won't expire.
    @discardableResult
    public func keepTemporaryRecord(id: String) -> Bool {
        guard let idx = state.received.firstIndex(where: { $0.id == id }),
              state.received[idx].isTemporary else { return false }
        let rec = state.received[idx]
        var newRelPath = rec.relativePath
        if let rel = rec.relativePath {
            let src = Self.documentsDirectory.appendingPathComponent(rel)
            let fm = FileManager.default
            if fm.fileExists(atPath: src.path) {
                let inbox = Self.inboxDirectory
                let baseName = src.lastPathComponent
                var dest = inbox.appendingPathComponent(baseName)
                for attempt in 0..<10_000 {
                    let cand = rec.kind == "folder"
                        ? (attempt == 0 ? baseName : "\(baseName) (\(attempt + 1))")
                        : FerryValidation.dedupName(baseName, attempt: attempt)
                    let url = inbox.appendingPathComponent(cand)
                    if !fm.fileExists(atPath: url.path) {
                        dest = url
                        break
                    }
                }
                do {
                    try fm.moveItem(at: src, to: dest)
                    newRelPath = "Inbox/\(dest.lastPathComponent)"
                } catch {
                    return false
                }
            }
        }
        mutate { st in
            guard let i = st.received.firstIndex(where: { $0.id == id }) else { return }
            st.received[i].isTemporary = false
            st.received[i].expiresAt = nil
            st.received[i].relativePath = newRelPath
        }
        return true
    }

    public func sweepExpiredTemporary() {
        let now = UInt64(Date().timeIntervalSince1970)
        let docs = Self.documentsDirectory
        var removedIDs: Set<String> = []
        for rec in state.received where rec.isTemporary {
            if let exp = rec.expiresAt, exp <= now {
                if let rel = rec.relativePath {
                    let full = docs.appendingPathComponent(rel)
                    try? FileManager.default.removeItem(at: full)
                }
                removedIDs.insert(rec.id)
            }
        }
        if !removedIDs.isEmpty {
            mutate { st in
                st.received.removeAll { removedIDs.contains($0.id) }
            }
        }
    }

    public static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    public static var inboxDirectory: URL {
        let dir = documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var temporaryDirectory: URL {
        let dir = documentsDirectory.appendingPathComponent("Temporary", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func mutate(_ block: @escaping (inout State) -> Void) {
        if Thread.isMainThread {
            var next = state
            block(&next)
            state = next
            saveLocked()
        } else {
            DispatchQueue.main.sync {
                var next = self.state
                block(&next)
                self.state = next
                self.saveLocked()
            }
        }
    }

    private func saveLocked() {
        if let data = try? encoder.encode(state) {
            try? data.write(to: stateURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func cleanDeviceName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = String(trimmed.prefix(32))
        return clean.isEmpty ? "iPhone" : clean
    }
}
