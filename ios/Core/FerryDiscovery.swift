import Foundation
import Network

/// Discovers Ferry peers via Bonjour (_ferry._tcp) on LAN plus cached and manual
/// Tailscale endpoints, probing /v2/info concurrently and preferring LAN over Tailscale.
@MainActor
public final class FerryDiscovery: ObservableObject {
    @Published public private(set) var peers: [FerryPeer] = []
    @Published public private(set) var isScanning: Bool = false

    private let store: FerryStore
    private var browser: NWBrowser?
    private var discoveredEndpoints: [String: (host: String, port: UInt16, via: ReachVia)] = [:]
    private var probeTask: Task<Void, Never>?

    public init(store: FerryStore = .shared) {
        self.store = store
    }

    public func start() {
        stop()
        isScanning = true
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: FerryConstants.bonjourType, domain: "local."), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            Task { @MainActor in
                for res in results {
                    self.resolveBonjour(res.endpoint)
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
        probeTask?.cancel()
        probeTask = nil
        isScanning = false
    }

    public func refresh() {
        probeTask?.cancel()
        isScanning = true
        probeTask = Task { [weak self] in
            guard let self else { return }
            await self.probeAllCandidates()
            self.isScanning = false
        }
    }

    private func resolveBonjour(_ endpoint: NWEndpoint) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "com.xorvo.ferry.resolve")
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   case .hostPort(let host, let port) = remote {
                    let hostStr = Self.cleanHost(host)
                    let portVal = port.rawValue
                    let key = "\(hostStr):\(portVal)"
                    let via: ReachVia = FerryValidation.isTailscaleIP(hostStr) ? .tailscale : .lan
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.discoveredEndpoints[key] == nil {
                            self.discoveredEndpoints[key] = (hostStr, portVal, via)
                            self.refresh()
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

    private func probeAllCandidates() async {
        var candidates: [(host: String, port: UInt16, via: ReachVia)] = []
        var seen: Set<String> = []

        func add(_ host: String, _ port: UInt16, _ via: ReachVia) {
            let key = "\(host):\(port)"
            if seen.insert(key).inserted {
                candidates.append((host, port, via))
            }
        }

        for (_, ep) in discoveredEndpoints {
            add(ep.host, ep.port, ep.via)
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
                        timeout: 1.5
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
                }
                if let existing = byDevice[peer.deviceID], existing.via <= peer.via {
                    continue
                }
                byDevice[peer.deviceID] = peer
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
    }

    private static func parseHostPort(_ raw: String) -> (String, UInt16)? {
        if let idx = raw.lastIndex(of: ":"), let port = UInt16(raw[raw.index(after: idx)...]) {
            let host = String(raw[..<idx]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return (host, port)
        }
        return (raw, FerryConstants.defaultPort)
    }
}
