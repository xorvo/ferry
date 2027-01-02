import Foundation
import Network

/// Discovers Ferry peers via Bonjour (_ferry._tcp) on LAN plus cached and manual
/// Tailscale endpoints, probing /v2/info concurrently and preferring LAN over Tailscale.
@MainActor
public final class FerryDiscovery: ObservableObject {
    @Published public private(set) var peers: [FerryPeer] = []
    @Published public private(set) var nearbyFleets: [DiscoveredFleet] = []
    @Published public private(set) var isScanning: Bool = false

    public var onHubsDiscovered: (([FerryPeer]) -> Void)?

    private let store: FerryStore
    private var browser: NWBrowser?
    private var endpointByService: [NWEndpoint: (host: String, port: UInt16, via: ReachVia)] = [:]
    private var tailscaleHintByService: [NWEndpoint: (host: String, port: UInt16)] = [:]
    private var probeTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?

    public init(store: FerryStore = .shared) {
        self.store = store
        self.peers = Self.offlinePeersFromCache(store: store)
    }

    private static func offlinePeersFromCache(store: FerryStore) -> [FerryPeer] {
        let myID = store.deviceID
        var list: [FerryPeer] = []
        for (_, cached) in store.state.cachedPeers where cached.deviceID != myID {
            if let first = cached.endpoints.first, let (h, p) = parseHostPort(first) {
                list.append(FerryPeer(
                    deviceID: cached.deviceID,
                    name: cached.name,
                    platform: cached.platform,
                    host: h,
                    port: p,
                    via: .cached,
                    fleetVerified: true,
                    policy: .ask,
                    inviting: false,
                    online: false,
                    folders: cached.folders.isEmpty ? ["Inbox"] : cached.folders,
                    temporary: cached.temporary
                ))
            }
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func start() {
        stop()
        isScanning = true
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: FerryConstants.bonjourType, domain: "local."), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, changes in
            guard let self else { return }
            Task { @MainActor in
                var changed = false
                for change in changes {
                    switch change {
                    case .removed(let res):
                        if self.endpointByService.removeValue(forKey: res.endpoint) != nil
                            || self.tailscaleHintByService.removeValue(forKey: res.endpoint) != nil {
                            changed = true
                        }
                    case .added(let res):
                        if self.recordBonjourMetadata(res) { changed = true }
                        self.resolveBonjour(res.endpoint)
                    case .changed(_, let newRes, _):
                        if self.recordBonjourMetadata(newRes) { changed = true }
                        self.resolveBonjour(newRes.endpoint)
                    default:
                        break
                    }
                }
                for res in results {
                    if self.recordBonjourMetadata(res) { changed = true }
                    if self.endpointByService[res.endpoint] == nil {
                        self.resolveBonjour(res.endpoint)
                    }
                }
                if changed {
                    self.scheduleDebouncedRefresh()
                }
            }
        }
        browser.start(queue: DispatchQueue(label: "com.xorvo.ferry.browser"))
        self.browser = browser
        refresh()
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        debounceTask?.cancel()
        debounceTask = nil
        probeTask?.cancel()
        probeTask = nil
        endpointByService.removeAll()
        tailscaleHintByService.removeAll()
        isScanning = false
    }

    public func refresh() {
        debounceTask?.cancel()
        probeTask?.cancel()
        isScanning = true
        probeTask = Task { [weak self] in
            guard let self else { return }
            await self.probeAllCandidates()
            if !Task.isCancelled {
                self.isScanning = false
            }
        }
    }

    public func bestHub(excluding deviceID: String) -> FerryPeer? {
        peers.filter { $0.online && $0.fleetVerified && $0.canBuffer && $0.deviceID != deviceID }
            .sorted { a, b in
                let aDesktop = (a.platform == "macos" || a.platform == "linux")
                let bDesktop = (b.platform == "macos" || b.platform == "linux")
                if aDesktop != bDesktop { return aDesktop }
                if a.via != b.via { return a.via < b.via }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            .first
    }

    public func probeAddress(_ raw: String) async -> FerryPeer? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let (host, port) = Self.parseHostPort(trimmed) else { return nil }
        let via: ReachVia = FerryValidation.isTailscaleIP(host) ? .tailscale : .lan
        let client = FerryClient(
            host: host,
            port: port,
            deviceID: store.deviceID,
            fleetKey: store.fleetKey,
            timeout: 3.0,
            resourceTimeout: 4.0
        )
        guard let (info, verified, _) = try? await client.getInfo(),
              info.deviceID != store.deviceID else {
            return nil
        }
        return FerryPeer(
            deviceID: info.deviceID,
            name: info.name,
            platform: info.platform,
            host: host,
            port: port,
            via: via,
            fleetVerified: verified,
            fleetID: info.fleetID,
            fleetName: info.fleetName,
            fleetVisible: info.fleetVisible ?? false,
            canApproveJoins: info.canApproveJoins ?? false,
            canBuffer: info.canBuffer ?? false,
            ips: info.ips ?? [],
            policy: info.policy,
            inviting: info.inviting ?? false,
            online: true,
            folders: info.folders,
            temporary: info.temporary
        )
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func recordBonjourMetadata(_ res: NWBrowser.Result) -> Bool {
        guard case .bonjour(let txt) = res.metadata else { return false }
        let dict = txt.dictionary
        if let ts = dict["ts"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           FerryValidation.isTailscaleIP(ts) {
            let port = endpointByService[res.endpoint]?.port ?? FerryConstants.defaultPort
            let prev = tailscaleHintByService[res.endpoint]
            if prev?.host != ts || prev?.port != port {
                tailscaleHintByService[res.endpoint] = (ts, port)
                return true
            }
        }
        return false
    }

    private func resolveBonjour(_ endpoint: NWEndpoint) {
        let tcpParams = NWParameters.tcp
        tcpParams.includePeerToPeer = true
        if let ipOpts = tcpParams.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: tcpParams)
        let queue = DispatchQueue(label: "com.xorvo.ferry.resolve")
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   case .hostPort(let host, let port) = remote {
                    let hostStr = Self.cleanHost(host)
                    let portVal = port.rawValue
                    // Skip link-local IPv6 addresses that cannot be reached without scope IDs
                    if !hostStr.contains(":") {
                        let via: ReachVia = FerryValidation.isTailscaleIP(hostStr) ? .tailscale : .lan
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let existing = self.endpointByService[endpoint]
                            if existing?.host != hostStr || existing?.port != portVal {
                                self.endpointByService[endpoint] = (hostStr, portVal, via)
                                self.scheduleDebouncedRefresh()
                            }
                        }
                    }
                }
                conn.cancel()
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2.0) {
            conn.cancel()
        }
    }

    nonisolated private static func cleanHost(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let v4):
            let s = "\(v4)"
            return s.split(separator: "%").first.map(String.init) ?? s
        case .ipv6(let v6):
            let s = "\(v6)"
            return s.split(separator: "%").first.map(String.init) ?? s
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    private func probeAllCandidates(allowDirectoryFollowUp: Bool = true) async {
        var candidates: [(host: String, port: UInt16, via: ReachVia)] = []
        var seen: Set<String> = []

        func add(_ host: String, _ port: UInt16, _ via: ReachVia) {
            let key = "\(host):\(port)"
            if seen.insert(key).inserted {
                candidates.append((host, port, via))
            }
        }

        for (_, ep) in endpointByService {
            add(ep.host, ep.port, ep.via)
        }
        for (_, ts) in tailscaleHintByService {
            add(ts.host, ts.port, .tailscale)
        }
        for (_, cached) in store.state.cachedPeers {
            for ep in cached.endpoints {
                if let (h, p) = Self.parseHostPort(ep) {
                    let via: ReachVia = FerryValidation.isTailscaleIP(h)
                        ? .tailscale
                        : (FerryValidation.isPrivateLANIP(h) ? .lan : .cached)
                    add(h, p, via)
                }
            }
        }
        for ep in store.state.manualHosts {
            if let (h, p) = Self.parseHostPort(ep) {
                let via: ReachVia = FerryValidation.isTailscaleIP(h) ? .tailscale : .lan
                add(h, p, via)
            }
        }

        let myID = store.deviceID
        let fk = store.fleetKey

        var byDevice: [String: FerryPeer] = [:]
        await withTaskGroup(of: FerryPeer?.self) { group in
            for cand in candidates {
                group.addTask {
                    let client = FerryClient(
                        host: cand.host,
                        port: cand.port,
                        deviceID: myID,
                        fleetKey: fk,
                        timeout: 3.0,
                        resourceTimeout: 4.0
                    )
                    guard let (info, verified, _) = try? await client.getInfo(),
                          info.deviceID != myID else {
                        return nil
                    }
                    return FerryPeer(
                        deviceID: info.deviceID,
                        name: info.name,
                        platform: info.platform,
                        host: cand.host,
                        port: cand.port,
                        via: cand.via,
                        fleetVerified: verified,
                        fleetID: info.fleetID,
                        fleetName: info.fleetName,
                        fleetVisible: info.fleetVisible ?? false,
                        canApproveJoins: info.canApproveJoins ?? false,
                        ips: info.ips ?? [],
                        policy: info.policy,
                        inviting: info.inviting ?? false,
                        online: true,
                        folders: info.folders,
                        temporary: info.temporary
                    )
                }
            }
            for await peer in group {
                guard let peer else { continue }
                if peer.fleetVerified {
                    store.upsertCachedPeer(
                        deviceID: peer.deviceID,
                        name: peer.name,
                        platform: peer.platform,
                        endpoint: "\(peer.host):\(peer.port)",
                        folders: peer.folders,
                        temporary: peer.temporary
                    )
                    for extraIP in peer.ips where extraIP != peer.host {
                        store.upsertCachedPeer(
                            deviceID: peer.deviceID,
                            name: peer.name,
                            platform: peer.platform,
                            endpoint: "\(extraIP):\(peer.port)",
                            folders: peer.folders,
                            temporary: peer.temporary
                        )
                    }
                }
                if let existing = byDevice[peer.deviceID], existing.via <= peer.via {
                    continue
                }
                byDevice[peer.deviceID] = peer
            }
        }

        if Task.isCancelled { return }

        // Bidirectional Fleet peer directory sync (LAN + Tailscale IPs) so every Fleet
        // device registers itself with the hub and learns about all other Fleet devices.
        // Prefer always-on desktop/Linux hubs first when available.
        let verifiedPeers = byDevice.values.filter { $0.fleetVerified && $0.online }.sorted { a, b in
            let aHub = (a.platform == "macos" || a.platform == "linux")
            let bHub = (b.platform == "macos" || b.platform == "linux")
            if aHub != bHub { return aHub }
            return a.via < b.via
        }
        if allowDirectoryFollowUp, let fk, let firstVerified = verifiedPeers.first {
            let beforeSnapshot = Set(store.state.cachedPeers.flatMap { id, p in p.endpoints.map { "\(id)|\($0)" } })
            var outgoing: [FleetPeerInfo] = []
            let selfEps = FerryNet.localIPv4Addresses().map { "\($0):\(FerryConstants.defaultPort)" }
            if !selfEps.isEmpty {
                outgoing.append(FleetPeerInfo(
                    deviceID: myID,
                    name: store.deviceName,
                    platform: "ios",
                    endpoints: selfEps
                ))
            }
            for (_, cp) in store.state.cachedPeers where cp.deviceID != myID && !cp.endpoints.isEmpty {
                outgoing.append(FleetPeerInfo(
                    deviceID: cp.deviceID,
                    name: cp.name,
                    platform: cp.platform,
                    endpoints: cp.endpoints
                ))
            }
            let dirClient = FerryClient(
                host: firstVerified.host,
                port: firstVerified.port,
                deviceID: myID,
                fleetKey: fk,
                timeout: 3.0,
                resourceTimeout: 4.0
            )
            if let dir = try? await dirClient.syncFleetPeers(outgoing) {
                store.mergeFleetPeers(dir)
                let afterSnapshot = Set(store.state.cachedPeers.flatMap { id, p in p.endpoints.map { "\(id)|\($0)" } })
                if !afterSnapshot.subtracting(beforeSnapshot).isEmpty {
                    await probeAllCandidates(allowDirectoryFollowUp: false)
                    return
                }
            }
        }

        // Include offline cached fleet peers so the user can see their known fleet
        for (_, cached) in store.state.cachedPeers where cached.deviceID != myID && byDevice[cached.deviceID] == nil {
            if let first = cached.endpoints.first, let (h, p) = Self.parseHostPort(first) {
                byDevice[cached.deviceID] = FerryPeer(
                    deviceID: cached.deviceID,
                    name: cached.name,
                    platform: cached.platform,
                    host: h,
                    port: p,
                    via: .cached,
                    fleetVerified: true,
                    policy: .ask,
                    inviting: false,
                    online: false,
                    folders: cached.folders.isEmpty ? ["Inbox"] : cached.folders,
                    temporary: cached.temporary
                )
            }
        }

        let sorted = byDevice.values.sorted { a, b in
            if a.online != b.online { return a.online }
            if a.fleetVerified != b.fleetVerified { return a.fleetVerified }
            if a.canSend != b.canSend { return a.canSend }
            if a.via != b.via { return a.via < b.via }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        self.peers = sorted

        let onlineHubs = sorted.filter { $0.online && $0.fleetVerified && $0.canBuffer }
        if !onlineHubs.isEmpty {
            onHubsDiscovered?(onlineHubs)
        }

        let myFleetID = fk?.fleetID
        let fleetCandidates = sorted.filter { $0.online && !$0.fleetVerified && $0.fleetVisible && $0.fleetID != nil && $0.fleetID != myFleetID }
        let grouped = Dictionary(grouping: fleetCandidates, by: { $0.fleetID! })
        self.nearbyFleets = grouped.map { fid, members in
            let name = members.compactMap(\.fleetName).first(where: { !$0.isEmpty }) ?? "Fleet \(fid.prefix(6))"
            return DiscoveredFleet(fleetID: fid, fleetName: name, peers: members)
        }.sorted { $0.approvers.count > $1.approvers.count }
    }

    private static func parseHostPort(_ raw: String) -> (String, UInt16)? {
        if let idx = raw.lastIndex(of: ":"), let port = UInt16(raw[raw.index(after: idx)...]) {
            let host = String(raw[..<idx]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return (host, port)
        }
        return (raw, FerryConstants.defaultPort)
    }
}
