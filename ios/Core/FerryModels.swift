import Foundation

public enum FerryConstants {
    public static let protocolVersion: UInt8 = 2
    public static let defaultPort: UInt16 = 7337
    public static let appGroupID = "group.com.xorvo.ferry"
    public static let bonjourType = "_ferry._tcp"
    public static let maxTextBytes = 1024 * 1024
}

public enum FerryPolicy: String, Codable, CaseIterable, Identifiable {
    case ask = "ask"
    case fleetOnly = "fleet_only"
    case open = "open"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ask: return "Ask (Auto-accept Fleet)"
        case .fleetOnly: return "Fleet Only"
        case .open: return "Everyone on Network"
        }
    }

    public var shortName: String {
        switch self {
        case .ask: return "Ask"
        case .fleetOnly: return "Fleet Only"
        case .open: return "Open"
        }
    }

    public var summary: String {
        switch self {
        case .ask:
            return "Your Fleet devices send automatically. Other nearby devices prompt you to Accept or Accept & Trust."
        case .fleetOnly:
            return "Only your Fleet devices can send to this iPhone. Other devices are ignored."
        case .open:
            return "Any device on your LAN or Tailscale can send files without prompting."
        }
    }
}

public enum OfferDecision: String, Codable {
    case accept
    case acceptAndTrust = "accept_and_trust"
    case decline
}

public struct PendingIncomingOffer: Identifiable, Equatable {
    public let id: String
    public let senderName: String
    public let senderDeviceID: String
    public let kind: OfferKind
    public let summary: String
    public let destinationLabel: String
    public let totalBytes: UInt64
    public let createdAt: Date

    public init(
        id: String,
        senderName: String,
        senderDeviceID: String,
        kind: OfferKind,
        summary: String,
        destinationLabel: String,
        totalBytes: UInt64,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.senderName = senderName
        self.senderDeviceID = senderDeviceID
        self.kind = kind
        self.summary = summary
        self.destinationLabel = destinationLabel
        self.totalBytes = totalBytes
        self.createdAt = createdAt
    }
}

public enum FerryLifetime: String, Codable, CaseIterable, Identifiable {
    case quarter = "15m"
    case hour = "1h"
    case day = "24h"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .quarter: return "For 15 minutes"
        case .hour: return "For 1 hour"
        case .day: return "For 24 hours"
        }
    }

    public var chipLabel: String {
        switch self {
        case .quarter: return "15m"
        case .hour: return "1h"
        case .day: return "24h"
        }
    }

    public var seconds: UInt64 {
        switch self {
        case .quarter: return 900
        case .hour: return 3600
        case .day: return 86400
        }
    }
}

public enum FerryDestination: Equatable, Hashable, Codable {
    case folder(String)
    case temporary(FerryLifetime)

    public static let inbox = FerryDestination.folder("Inbox")

    public var label: String {
        switch self {
        case .folder(let name): return name
        case .temporary(let lt): return lt.label
        }
    }

    public var chipLabel: String {
        switch self {
        case .folder(let name): return name
        case .temporary(let lt): return lt.chipLabel
        }
    }

    public var isTemporary: Bool {
        if case .temporary = self { return true }
        return false
    }

    private enum CodingKeys: String, CodingKey {
        case folder
        case temporary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let f = try c.decodeIfPresent(String.self, forKey: .folder) {
            self = .folder(f)
        } else if let t = try c.decodeIfPresent(FerryLifetime.self, forKey: .temporary) {
            self = .temporary(t)
        } else {
            self = .inbox
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .folder(let name):
            try c.encode(name, forKey: .folder)
        case .temporary(let lt):
            try c.encode(lt, forKey: .temporary)
        }
    }
}

public struct InfoResponse: Codable {
    public let version: UInt8
    public let deviceID: String
    public let name: String
    public let platform: String
    public let certFP: String
    public let fleetID: String?
    public let fleetName: String?
    public let fleetVisible: Bool?
    public let canApproveJoins: Bool?
    public let canBuffer: Bool?
    public let ips: [String]?
    public let folders: [String]
    public let temporary: Bool
    public let policy: FerryPolicy
    public let inviting: Bool?
    public let serverProof: String?

    enum CodingKeys: String, CodingKey {
        case version
        case deviceID = "device_id"
        case name
        case platform
        case certFP = "cert_fp"
        case fleetID = "fleet_id"
        case fleetName = "fleet_name"
        case fleetVisible = "fleet_visible"
        case canApproveJoins = "can_approve_joins"
        case canBuffer = "can_buffer"
        case ips
        case folders
        case temporary
        case policy
        case inviting
        case serverProof = "server_proof"
    }
}

public struct FleetPeerInfo: Codable, Equatable {
    public let deviceID: String
    public let name: String
    public let platform: String
    public let endpoints: [String]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case platform
        case endpoints
    }

    public init(deviceID: String, name: String, platform: String, endpoints: [String]) {
        self.deviceID = deviceID
        self.name = name
        self.platform = platform
        self.endpoints = endpoints
    }
}

public struct FleetBundle: Codable {
    public let fleetKeyHex: String
    public let fleetName: String
    public let fleetVisible: Bool
    public let knownPeers: [FleetPeerInfo]

    enum CodingKeys: String, CodingKey {
        case fleetKeyHex = "fleet_key_hex"
        case fleetName = "fleet_name"
        case fleetVisible = "fleet_visible"
        case knownPeers = "known_peers"
    }

    public init(fleetKeyHex: String, fleetName: String, fleetVisible: Bool = true, knownPeers: [FleetPeerInfo] = []) {
        self.fleetKeyHex = fleetKeyHex
        self.fleetName = fleetName
        self.fleetVisible = fleetVisible
        self.knownPeers = knownPeers
    }
}

public struct FleetPeersResponse: Codable {
    public let fleetName: String
    public let fleetVisible: Bool
    public let peers: [FleetPeerInfo]

    enum CodingKeys: String, CodingKey {
        case fleetName = "fleet_name"
        case fleetVisible = "fleet_visible"
        case peers
    }
}

public struct FleetPeersSyncRequest: Codable {
    public let peers: [FleetPeerInfo]

    public init(peers: [FleetPeerInfo]) {
        self.peers = peers
    }
}

public struct HubOfferRequest: Codable {
    public let targetDeviceID: String
    public let targetName: String
    public let senderName: String
    public let destination: FerryDestination
    public let kind: OfferKind
    public let rootName: String?
    public let emptyDirs: [String]
    public let items: [OfferItem]
    public let text: String?
    public let save: Bool

    enum CodingKeys: String, CodingKey {
        case targetDeviceID = "target_device_id"
        case targetName = "target_name"
        case senderName = "sender_name"
        case destination
        case kind
        case rootName = "root_name"
        case emptyDirs = "empty_dirs"
        case items
        case text
        case save
    }

    public init(
        targetDeviceID: String,
        targetName: String,
        senderName: String,
        destination: FerryDestination,
        kind: OfferKind,
        rootName: String? = nil,
        emptyDirs: [String] = [],
        items: [OfferItem] = [],
        text: String? = nil,
        save: Bool = false
    ) {
        self.targetDeviceID = targetDeviceID
        self.targetName = targetName
        self.senderName = senderName
        self.destination = destination
        self.kind = kind
        self.rootName = rootName
        self.emptyDirs = emptyDirs
        self.items = items
        self.text = text
        self.save = save
    }
}

public struct HubOfferResponse: Codable {
    public let status: String
    public let bundleID: String
    public let uploadToken: String?
    public let expiresAt: UInt64

    enum CodingKeys: String, CodingKey {
        case status
        case bundleID = "bundle_id"
        case uploadToken = "upload_token"
        case expiresAt = "expires_at"
    }
}

public struct HubCommitResponse: Codable {
    public let status: String
    public let bundleID: String
    public let expiresAt: UInt64
    public let saved: [SavedItem]

    enum CodingKeys: String, CodingKey {
        case status
        case bundleID = "bundle_id"
        case expiresAt = "expires_at"
        case saved
    }
}

public struct HubBundleItem: Codable {
    public let index: Int
    public let path: String
    public let size: UInt64
    public let sha256: String
}

public struct HubBundleSummary: Codable {
    public let bundleID: String
    public let targetDeviceID: String
    public let targetName: String?
    public let senderDeviceID: String
    public let senderName: String
    public let destination: FerryDestination
    public let kind: OfferKind
    public let rootName: String?
    public let emptyDirs: [String]?
    public let items: [HubBundleItem]
    public let text: String?
    public let save: Bool?
    public let totalBytes: UInt64
    public let createdAt: UInt64
    public let expiresAt: UInt64

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case targetDeviceID = "target_device_id"
        case targetName = "target_name"
        case senderDeviceID = "sender_device_id"
        case senderName = "sender_name"
        case destination
        case kind
        case rootName = "root_name"
        case emptyDirs = "empty_dirs"
        case items
        case text
        case save
        case totalBytes = "total_bytes"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

public struct HubPendingResponse: Codable {
    public let hubName: String
    public let bundles: [HubBundleSummary]

    enum CodingKeys: String, CodingKey {
        case hubName = "hub_name"
        case bundles
    }
}

public enum FerryNet {
    public static func isRoutablePeerHost(_ host: String) -> Bool {
        if host.hasPrefix("127.") || host.hasPrefix("169.254.") ||
           host.hasPrefix("192.0.0.") || host.hasPrefix("198.18.") ||
           host == "172.17.0.1" || host == "192.168.122.1" {
            return false
        }
        return FerryValidation.isTailscaleIP(host) || FerryValidation.isPrivateLANIP(host)
    }

    public static func localIPv4Addresses() -> [String] {
        var lan: [String] = []
        var ts: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0,
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let ifName = String(cString: cur.pointee.ifa_name).lowercased()
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if FerryValidation.isTailscaleIP(ip) {
                        if !ts.contains(ip) { ts.append(ip) }
                    } else if ifName.hasPrefix("en") && isRoutablePeerHost(ip) && !lan.contains(ip) {
                        // Only advertise real Wi-Fi/Ethernet LAN IPv4 (skip cellular pdp_ip*, awdl*, llw*)
                        lan.append(ip)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return lan.sorted() + ts.sorted()
    }
}

public struct FleetJoinRequestPayload: Codable {
    public let requestID: String
    public let deviceID: String
    public let name: String
    public let platform: String
    public let clientEphemeralPub: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case deviceID = "device_id"
        case name
        case platform
        case clientEphemeralPub = "client_ephemeral_pub"
    }
}

public struct FleetJoinRequestResponse: Codable {
    public let status: String
    public let requestID: String
    public let statusToken: String
    public let safetyCode: String
    public let pollAfterMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case status
        case requestID = "request_id"
        case statusToken = "status_token"
        case safetyCode = "safety_code"
        case pollAfterMs = "poll_after_ms"
    }
}

public struct FleetJoinStatusResponse: Codable {
    public let status: String
    public let serverEphemeralPub: String?
    public let salt: String?
    public let nonce: String?
    public let ciphertext: String?

    enum CodingKeys: String, CodingKey {
        case status
        case serverEphemeralPub = "server_ephemeral_pub"
        case salt
        case nonce
        case ciphertext
    }

    public init(
        status: String,
        serverEphemeralPub: String? = nil,
        salt: String? = nil,
        nonce: String? = nil,
        ciphertext: String? = nil
    ) {
        self.status = status
        self.serverEphemeralPub = serverEphemeralPub
        self.salt = salt
        self.nonce = nonce
        self.ciphertext = ciphertext
    }
}

public struct PendingJoinRequest: Identifiable, Equatable {
    public let id: String
    public let deviceID: String
    public let name: String
    public let platform: String
    public let safetyCode: String
    public let createdAt: Date

    public init(id: String, deviceID: String, name: String, platform: String, safetyCode: String, createdAt: Date = Date()) {
        self.id = id
        self.deviceID = deviceID
        self.name = name
        self.platform = platform
        self.safetyCode = safetyCode
        self.createdAt = createdAt
    }
}

public struct DiscoveredFleet: Identifiable, Equatable {
    public let fleetID: String
    public let fleetName: String
    public let peers: [FerryPeer]

    public var id: String { fleetID }
    public var approvers: [FerryPeer] { peers.filter { $0.online && $0.canApproveJoins } }
    public var viaSummary: String {
        let labels = peers.filter(\.online).map(\.via.label)
        var seen: [String] = []
        for l in labels where !seen.contains(l) { seen.append(l) }
        return seen.joined(separator: " & ")
    }
}

public enum OfferKind: String, Codable {
    case files
    case folder
    case text
}

public struct OfferItem: Codable {
    public let path: String
    public let size: UInt64

    public init(path: String, size: UInt64) {
        self.path = path
        self.size = size
    }
}

public struct OfferRequest: Codable {
    public let senderName: String
    public let destination: FerryDestination
    public let kind: OfferKind
    public let rootName: String?
    public let emptyDirs: [String]
    public let items: [OfferItem]
    public let text: String?
    public let save: Bool

    enum CodingKeys: String, CodingKey {
        case senderName = "sender_name"
        case destination
        case kind
        case rootName = "root_name"
        case emptyDirs = "empty_dirs"
        case items
        case text
        case save
    }

    public init(
        senderName: String,
        destination: FerryDestination,
        kind: OfferKind,
        rootName: String? = nil,
        emptyDirs: [String] = [],
        items: [OfferItem] = [],
        text: String? = nil,
        save: Bool = false
    ) {
        self.senderName = senderName
        self.destination = destination
        self.kind = kind
        self.rootName = rootName
        self.emptyDirs = emptyDirs
        self.items = items
        self.text = text
        self.save = save
    }
}

public struct OfferResponse: Codable {
    public let status: String
    public let transferID: String?
    public let uploadToken: String?
    public let clipboard: Bool?
    public let savedAs: String?
    public let pollAfterMs: UInt64?
    public let statusToken: String?

    enum CodingKeys: String, CodingKey {
        case status
        case transferID = "transfer_id"
        case uploadToken = "upload_token"
        case clipboard
        case savedAs = "saved_as"
        case pollAfterMs = "poll_after_ms"
        case statusToken = "status_token"
    }
}

public struct TransferStatusResponse: Codable {
    public let status: String
    public let uploadToken: String?
    public let clipboard: Bool?
    public let savedAs: String?
    public let fleetToken: String?

    enum CodingKeys: String, CodingKey {
        case status
        case uploadToken = "upload_token"
        case clipboard
        case savedAs = "saved_as"
        case fleetToken = "fleet_token"
    }

    public init(
        status: String,
        uploadToken: String? = nil,
        clipboard: Bool? = nil,
        savedAs: String? = nil,
        fleetToken: String? = nil
    ) {
        self.status = status
        self.uploadToken = uploadToken
        self.clipboard = clipboard
        self.savedAs = savedAs
        self.fleetToken = fleetToken
    }
}

public struct ItemUploadResponse: Codable {
    public let index: Int
    public let size: UInt64
    public let sha256: String
}

public struct CommitItem: Codable {
    public let index: Int
    public let sha256: String

    public init(index: Int, sha256: String) {
        self.index = index
        self.sha256 = sha256
    }
}

public struct CommitRequest: Codable {
    public let items: [CommitItem]
}

public struct SavedItem: Codable {
    public let requested: String
    public let savedAs: String
    public let size: UInt64
    public let sha256: String
    public let expires: UInt64?

    enum CodingKeys: String, CodingKey {
        case requested
        case savedAs = "saved_as"
        case size
        case sha256
        case expires
    }
}

public struct CommitResponse: Codable {
    public let status: String
    public let saved: [SavedItem]
}

public struct JoinStartRequest: Codable {
    public let deviceID: String
    public let name: String
    public let clientEphemeralPub: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case clientEphemeralPub = "client_ephemeral_pub"
    }
}

public struct JoinStartResponse: Codable {
    public let sessionID: String
    public let serverEphemeralPub: String
    public let salt: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case serverEphemeralPub = "server_ephemeral_pub"
        case salt
    }
}

public struct JoinFinishRequest: Codable {
    public let sessionID: String
    public let clientMac: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case clientMac = "client_mac"
    }
}

public struct JoinFinishResponse: Codable {
    public let nonce: String
    public let ciphertext: String
    public let serverMac: String
    public let fleetID: String

    enum CodingKeys: String, CodingKey {
        case nonce
        case ciphertext
        case serverMac = "server_mac"
        case fleetID = "fleet_id"
    }
}

public struct ErrorResponse: Codable {
    public let error: String
}

public enum ReachVia: Int, Codable, Comparable {
    case lan = 0
    case tailscale = 1
    case cached = 2

    public static func < (lhs: ReachVia, rhs: ReachVia) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .lan: return "LAN"
        case .tailscale: return "Tailscale"
        case .cached: return "Saved"
        }
    }
}

public enum PeerAccessState: Equatable {
    case trusted
    case askRequired
    case open
    case locked

    public var label: String {
        switch self {
        case .trusted: return "Auto-accept"
        case .askRequired: return "Asks to accept"
        case .open: return "Open"
        case .locked: return "Fleet only"
        }
    }
}

public struct FerryPeer: Identifiable, Equatable {
    public let deviceID: String
    public let name: String
    public let platform: String
    public let host: String
    public let port: UInt16
    public let via: ReachVia
    public let fleetVerified: Bool
    public let fleetID: String?
    public let fleetName: String?
    public let fleetVisible: Bool
    public let canApproveJoins: Bool
    public let canBuffer: Bool
    public let ips: [String]
    public let policy: FerryPolicy
    public let inviting: Bool
    public let online: Bool
    public let folders: [String]
    public let temporary: Bool

    public init(
        deviceID: String,
        name: String,
        platform: String,
        host: String,
        port: UInt16,
        via: ReachVia,
        fleetVerified: Bool,
        fleetID: String? = nil,
        fleetName: String? = nil,
        fleetVisible: Bool = false,
        canApproveJoins: Bool = false,
        canBuffer: Bool = false,
        ips: [String] = [],
        policy: FerryPolicy,
        inviting: Bool,
        online: Bool,
        folders: [String],
        temporary: Bool
    ) {
        self.deviceID = deviceID
        self.name = name
        self.platform = platform
        self.host = host
        self.port = port
        self.via = via
        self.fleetVerified = fleetVerified
        self.fleetID = fleetID
        self.fleetName = fleetName
        self.fleetVisible = fleetVisible
        self.canApproveJoins = canApproveJoins
        self.canBuffer = canBuffer
        self.ips = ips
        self.policy = policy
        self.inviting = inviting
        self.online = online
        self.folders = folders
        self.temporary = temporary
    }

    public var id: String { deviceID }

    public var accessState: PeerAccessState {
        if fleetVerified { return .trusted }
        switch policy {
        case .ask: return .askRequired
        case .open: return .open
        case .fleetOnly: return .locked
        }
    }

    public var canSend: Bool {
        online && accessState != .locked
    }

    public var options: [FerryDestination] {
        var list = folders.map { FerryDestination.folder($0) }
        if temporary {
            list.append(contentsOf: FerryLifetime.allCases.map { FerryDestination.temporary($0) })
        }
        return list
    }

    public var platformIcon: String {
        switch platform.lowercased() {
        case "macos": return "desktopcomputer"
        case "linux": return "server.rack"
        case "ios", "android": return "iphone"
        default: return "laptopcomputer"
        }
    }
}

public struct CachedPeer: Codable, Equatable, Identifiable {
    public let deviceID: String
    public var name: String
    public var platform: String
    public var endpoints: [String] // "host:port"
    public var lastSeen: UInt64
    public var folders: [String]
    public var temporary: Bool

    public var id: String { deviceID }
}

public struct TransferProgress: Equatable {
    public let currentFile: String
    public let bytesSent: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let itemIndex: Int
    public let totalItems: Int

    public init(
        currentFile: String,
        bytesSent: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double = 0,
        itemIndex: Int,
        totalItems: Int
    ) {
        self.currentFile = currentFile
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.itemIndex = itemIndex
        self.totalItems = totalItems
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 1.0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytes)))
    }

    public var etaText: String? {
        guard bytesPerSecond > 1024, bytesSent < totalBytes else { return nil }
        let rem = Double(totalBytes - bytesSent) / bytesPerSecond
        if rem < 1 { return "<1s left" }
        if rem < 60 { return "\(Int(rem.rounded()))s left" }
        let m = Int(rem) / 60
        let s = Int(rem) % 60
        return "\(m)m \(s)s left"
    }

    public var speedText: String? {
        guard bytesPerSecond > 1024 else { return nil }
        return "\(FerryValidation.humanBytes(UInt64(bytesPerSecond)))/s"
    }
}

public struct IncomingProgress: Equatable {
    public let senderName: String
    public let currentFile: String
    public let bytesReceived: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let itemIndex: Int
    public let totalItems: Int

    public var fraction: Double {
        guard totalBytes > 0 else { return 1.0 }
        return min(1.0, max(0.0, Double(bytesReceived) / Double(totalBytes)))
    }

    public var speedText: String? {
        guard bytesPerSecond > 1024 else { return nil }
        return "\(FerryValidation.humanBytes(UInt64(bytesPerSecond)))/s"
    }
}

public struct ReceivedRecord: Identifiable, Codable, Equatable {
    public let id: String
    public let timestamp: Date
    public let senderName: String
    public let kind: String // "file" | "folder" | "text"
    public let title: String
    public var relativePath: String? // relative to Ferry Documents dir
    public let textContent: String?
    public let size: UInt64
    public var isTemporary: Bool
    public var expiresAt: UInt64?

    public var fullURL: URL? {
        guard let rel = relativePath,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return docs.appendingPathComponent(rel)
    }

    public var isImage: Bool {
        guard kind == "file", let ext = fullURL?.pathExtension.lowercased() else { return false }
        return ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff"].contains(ext)
    }

    public var isVideo: Bool {
        guard kind == "file", let ext = fullURL?.pathExtension.lowercased() else { return false }
        return ["mov", "mp4", "m4v"].contains(ext)
    }

    public var isMedia: Bool { isImage || isVideo }

    public var detectedURL: URL? {
        guard let text = textContent?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              !text.contains("\n"),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else { return nil }
        return url
    }

    public func remainingExpiryLabel(now: Date = Date()) -> String? {
        guard isTemporary, let exp = expiresAt else { return nil }
        let rem = Int64(exp) - Int64(now.timeIntervalSince1970)
        if rem <= 0 { return "Expiring…" }
        if rem < 60 { return "\(rem)s left" }
        if rem < 3600 { return "\(rem / 60)m left" }
        let h = rem / 3600
        let m = (rem % 3600) / 60
        return m > 0 ? "\(h)h \(m)m left" : "\(h)h left"
    }
}

public enum FerryValidation {
    public static func isValidFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix(".") else { return false }
        if name.contains("/") || name.contains("\\") { return false }
        for scalar in name.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) { return false }
            let v = scalar.value
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
        }
        return true
    }

    public static func isValidRelPath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasSuffix("/"), !rel.contains("\\") else {
            return false
        }
        let segs = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard segs.count <= 64 else { return false }
        for seg in segs {
            let s = String(seg)
            guard !s.isEmpty, s.utf8.count <= 255, s != ".", s != ".." else { return false }
            for scalar in s.unicodeScalars {
                if CharacterSet.controlCharacters.contains(scalar) { return false }
                let v = scalar.value
                if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            }
        }
        return true
    }

    public static func dedupName(_ name: String, attempt: Int) -> String {
        guard attempt > 0 else { return name }
        let suffix = " (\(attempt + 1))"
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let stem = name[..<dot]
            let ext = name[name.index(after: dot)...]
            return "\(stem)\(suffix).\(ext)"
        }
        return "\(name)\(suffix)"
    }

    public static func isTailscaleIP(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    public static func isPrivateLANIP(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return false
    }

    public static func humanBytes(_ n: UInt64) -> String {
        let f = Double(n)
        if f >= 1_073_741_824 { return String(format: "%.2f GiB", f / 1_073_741_824) }
        if f >= 1_048_576 { return String(format: "%.1f MiB", f / 1_048_576) }
        if f >= 1024 { return String(format: "%.1f KiB", f / 1024) }
        return "\(n) B"
    }
}
