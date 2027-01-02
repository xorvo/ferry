import Darwin
import Foundation

enum DaemonPolicy: String, Codable, CaseIterable, Identifiable {
    case ask = "ask"
    case fleetOnly = "fleet_only"
    case open = "open"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ask: return "Ask"
        case .fleetOnly: return "Fleet Only"
        case .open: return "Open"
        }
    }
}

enum OfferDecision: String, Codable {
    case accept
    case acceptAndTrust = "accept_and_trust"
    case decline
}

struct PendingOfferSummary: Codable, Identifiable, Equatable {
    let transferID: String
    let senderDeviceID: String
    let senderName: String
    let kind: String
    let summary: String
    let destination: String
    let itemCount: Int
    let totalBytes: UInt64
    let createdAt: UInt64
    let expiresAt: UInt64

    var id: String { transferID }

    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case senderDeviceID = "sender_device_id"
        case senderName = "sender_name"
        case kind
        case summary
        case destination
        case itemCount = "item_count"
        case totalBytes = "total_bytes"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

struct RecentReceived: Codable, Identifiable, Equatable {
    let id: String
    let timestamp: UInt64
    let senderName: String
    let kind: String
    let title: String
    let path: String?
    let size: UInt64
    let destination: String

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case senderName = "sender_name"
        case kind
        case title
        case path
        case size
        case destination
    }
}

struct ActiveTransferProgress: Codable, Identifiable, Equatable {
    let transferID: String
    let senderName: String
    let currentFile: String
    let bytesReceived: UInt64
    let totalBytes: UInt64
    let bytesPerSecond: UInt64
    let itemIndex: Int
    let totalItems: Int

    var id: String { transferID }

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesReceived) / Double(totalBytes)))
    }

    var percentInt: Int {
        Int((fraction * 100.0).rounded())
    }

    var speedText: String? {
        guard bytesPerSecond > 0 else { return nil }
        return "\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
    }

    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case senderName = "sender_name"
        case currentFile = "current_file"
        case bytesReceived = "bytes_received"
        case totalBytes = "total_bytes"
        case bytesPerSecond = "bytes_per_second"
        case itemIndex = "item_index"
        case totalItems = "total_items"
    }
}

struct PendingJoinSummary: Codable, Identifiable, Equatable {
    let requestID: String
    let deviceID: String
    let name: String
    let platform: String
    let safetyCode: String
    let createdAt: UInt64
    let expiresAt: UInt64

    var id: String { requestID }

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case deviceID = "device_id"
        case name
        case platform
        case safetyCode = "safety_code"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

struct HubQueueItemSummary: Codable, Identifiable, Equatable {
    let bundleID: String
    let senderName: String
    let targetDeviceID: String
    let targetName: String
    let summary: String
    let totalBytes: UInt64
    let createdAt: UInt64
    let expiresAt: UInt64

    var id: String { bundleID }

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case senderName = "sender_name"
        case targetDeviceID = "target_device_id"
        case targetName = "target_name"
        case summary
        case totalBytes = "total_bytes"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

struct DaemonStateSnapshot: Codable, Equatable {
    let deviceID: String
    let name: String
    let port: UInt16
    let policy: DaemonPolicy
    let fleetID: String?
    let fleetName: String?
    let fleetVisible: Bool
    let canApproveJoins: Bool
    let fleetHub: Bool
    let hubQueuedCount: Int
    let hubQueuedBytes: UInt64
    let hubQueuedBundles: [HubQueueItemSummary]
    let fleetToken: String?
    let activeInvitePin: String?
    let inviteExpiresAt: UInt64?
    let localIPs: [String]
    let folders: [String]
    let inboxPath: String
    let pendingOffers: [PendingOfferSummary]
    let pendingJoinRequests: [PendingJoinSummary]
    let activeTransfers: [ActiveTransferProgress]
    let recentReceived: [RecentReceived]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case port
        case policy
        case fleetID = "fleet_id"
        case fleetName = "fleet_name"
        case fleetVisible = "fleet_visible"
        case canApproveJoins = "can_approve_joins"
        case fleetHub = "fleet_hub"
        case hubQueuedCount = "hub_queued_count"
        case hubQueuedBytes = "hub_queued_bytes"
        case hubQueuedBundles = "hub_queued_bundles"
        case fleetToken = "fleet_token"
        case activeInvitePin = "active_invite_pin"
        case inviteExpiresAt = "invite_expires_at"
        case localIPs = "local_ips"
        case folders
        case inboxPath = "inbox_path"
        case pendingOffers = "pending_offers"
        case pendingJoinRequests = "pending_join_requests"
        case activeTransfers = "active_transfers"
        case recentReceived = "recent_received"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        name = try c.decode(String.self, forKey: .name)
        port = try c.decode(UInt16.self, forKey: .port)
        policy = try c.decode(DaemonPolicy.self, forKey: .policy)
        fleetID = try c.decodeIfPresent(String.self, forKey: .fleetID)
        fleetName = try c.decodeIfPresent(String.self, forKey: .fleetName)
        fleetVisible = try c.decodeIfPresent(Bool.self, forKey: .fleetVisible) ?? true
        canApproveJoins = try c.decodeIfPresent(Bool.self, forKey: .canApproveJoins) ?? true
        fleetHub = try c.decodeIfPresent(Bool.self, forKey: .fleetHub) ?? true
        hubQueuedCount = try c.decodeIfPresent(Int.self, forKey: .hubQueuedCount) ?? 0
        hubQueuedBytes = try c.decodeIfPresent(UInt64.self, forKey: .hubQueuedBytes) ?? 0
        hubQueuedBundles = try c.decodeIfPresent([HubQueueItemSummary].self, forKey: .hubQueuedBundles) ?? []
        fleetToken = try c.decodeIfPresent(String.self, forKey: .fleetToken)
        activeInvitePin = try c.decodeIfPresent(String.self, forKey: .activeInvitePin)
        inviteExpiresAt = try c.decodeIfPresent(UInt64.self, forKey: .inviteExpiresAt)
        localIPs = try c.decode([String].self, forKey: .localIPs)
        folders = try c.decode([String].self, forKey: .folders)
        inboxPath = try c.decode(String.self, forKey: .inboxPath)
        pendingOffers = try c.decode([PendingOfferSummary].self, forKey: .pendingOffers)
        pendingJoinRequests = try c.decodeIfPresent([PendingJoinSummary].self, forKey: .pendingJoinRequests) ?? []
        activeTransfers = try c.decodeIfPresent([ActiveTransferProgress].self, forKey: .activeTransfers) ?? []
        recentReceived = try c.decode([RecentReceived].self, forKey: .recentReceived)
    }
}

struct InviteOpenedPayload {
    let pin: String
    let expiresAt: UInt64
    let port: UInt16
    let fleetToken: String?
}

enum ControlClientError: LocalizedError {
    case socketUnavailable(String)
    case daemonError(String)
    case unexpectedResponse

    var errorDescription: String? {
        switch self {
        case .socketUnavailable(let msg): return msg
        case .daemonError(let msg): return msg
        case .unexpectedResponse: return "Unexpected response from Ferry daemon"
        }
    }
}

/// Synchronous Unix domain socket client for ~/.config/ferry/control.sock.
final class ControlClient: Sendable {
    let socketPath: String

    init(socketPath: String? = nil) {
        if let socketPath {
            self.socketPath = socketPath
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.socketPath = "\(home)/.config/ferry/control.sock"
        }
    }

    func getState(guiClient: Bool = true) throws -> DaemonStateSnapshot {
        let data = try sendJSON(["cmd": "get_state", "gui_client": guiClient])
        let obj = try parseObject(data)
        if let status = obj["status"] as? String, status == "error" {
            throw ControlClientError.daemonError((obj["message"] as? String) ?? "Unknown daemon error")
        }
        // Externally tagged serde enum: { "status": "state", ...snapshot fields } or check format
        // Note: serde #[serde(tag = "status")] with tuple variant serializes newtype struct fields inline!
        return try JSONDecoder().decode(DaemonStateSnapshot.self, from: data)
    }

    func setPolicy(_ policy: DaemonPolicy) throws {
        let data = try sendJSON(["cmd": "set_policy", "policy": policy.rawValue])
        try checkError(data)
    }

    func respondOffer(transferID: String, decision: OfferDecision) throws {
        let data = try sendJSON([
            "cmd": "respond_offer",
            "transfer_id": transferID,
            "decision": decision.rawValue,
        ])
        try checkError(data)
    }

    func respondJoinRequest(requestID: String, approve: Bool) throws {
        let data = try sendJSON([
            "cmd": "respond_join_request",
            "request_id": requestID,
            "approve": approve,
        ])
        try checkError(data)
    }

    func updateFleetConfig(
        fleetName: String? = nil,
        fleetVisible: Bool? = nil,
        canApproveJoins: Bool? = nil,
        fleetHub: Bool? = nil,
        createIfMissing: Bool = false
    ) throws {
        var body: [String: Any] = [
            "cmd": "update_fleet_config",
            "create_if_missing": createIfMissing,
        ]
        if let fleetName { body["fleet_name"] = fleetName }
        if let fleetVisible { body["fleet_visible"] = fleetVisible }
        if let canApproveJoins { body["can_approve_joins"] = canApproveJoins }
        if let fleetHub { body["fleet_hub"] = fleetHub }
        let data = try sendJSON(body)
        try checkError(data)
    }

    func openInvite(ttlSecs: UInt64 = 300) throws -> InviteOpenedPayload {
        let data = try sendJSON(["cmd": "open_invite", "ttl_secs": ttlSecs])
        let obj = try parseObject(data)
        if let status = obj["status"] as? String, status == "error" {
            throw ControlClientError.daemonError((obj["message"] as? String) ?? "Failed to open invite")
        }
        guard let pin = obj["pin"] as? String,
              let expNum = obj["expires_at"] as? NSNumber,
              let portNum = obj["port"] as? NSNumber else {
            throw ControlClientError.unexpectedResponse
        }
        return InviteOpenedPayload(
            pin: pin,
            expiresAt: expNum.uint64Value,
            port: portNum.uint16Value,
            fleetToken: obj["fleet_token"] as? String
        )
    }

    func closeInvite() throws {
        let data = try sendJSON(["cmd": "close_invite"])
        try checkError(data)
    }

    private func parseObject(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ControlClientError.unexpectedResponse
        }
        return obj
    }

    private func checkError(_ data: Data) throws {
        let obj = try parseObject(data)
        if let status = obj["status"] as? String, status == "error" {
            throw ControlClientError.daemonError((obj["message"] as? String) ?? "Daemon error")
        }
    }

    private func sendJSON(_ body: [String: Any]) throws -> Data {
        var payload = try JSONSerialization.data(withJSONObject: body)
        payload.append(0x0A) // newline

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlClientError.socketUnavailable("Could not create Unix socket")
        }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < maxLen else {
            throw ControlClientError.socketUnavailable("Control socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }

        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRC == 0 else {
            throw ControlClientError.socketUnavailable("Ferry daemon is not running")
        }

        try payload.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    throw ControlClientError.socketUnavailable("Write to Ferry daemon failed")
                }
                sent += n
            }
        }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                response.append(buf, count: n)
                if response.contains(0x0A) { break }
            } else {
                break
            }
        }
        if let nl = response.firstIndex(of: 0x0A) {
            response = response.prefix(upTo: nl)
        }
        guard !response.isEmpty else {
            throw ControlClientError.unexpectedResponse
        }
        return response
    }
}
