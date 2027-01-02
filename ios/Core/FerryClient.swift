import CryptoKit
import Foundation
import Security

public enum FerryClientError: LocalizedError {
    case invalidURL
    case missingCertFingerprint
    case protocolMismatch(UInt8)
    case fingerprintMismatch
    case pairingRequired(String)
    case declined
    case approvalTimedOut
    case cancelled
    case serverError(Int, String)
    case unexpectedResponse
    case hashMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid device address"
        case .missingCertFingerprint: return "Could not verify device certificate"
        case .protocolMismatch(let v): return "Incompatible Ferry protocol version \(v)"
        case .fingerprintMismatch: return "Device TLS certificate mismatch"
        case .pairingRequired(let msg): return msg
        case .declined: return "Transfer was declined by the receiver"
        case .approvalTimedOut: return "Timed out waiting for the receiver to accept"
        case .cancelled: return "Transfer cancelled"
        case .serverError(_, let msg): return msg
        case .unexpectedResponse: return "Unexpected response from receiver"
        case .hashMismatch(let name): return "Verification failed for \(name)"
        }
    }
}

public struct TextSendResult {
    public let clipboard: Bool
    public let savedAs: String?
    public let receivedFleetToken: String?
}

public struct FilesSendResult {
    public let saved: [SavedItem]
    public let receivedFleetToken: String?
}

/// Captures the peer's leaf TLS certificate SHA-256 fingerprint for channel-bound auth
/// while accepting self-signed Ferry server certificates.
private final class FingerprintSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var capturedFP: String?
    var onBytesSent: ((Int64, Int64) -> Void)?

    var serverCertFP: String? {
        lock.lock()
        defer { lock.unlock() }
        return capturedFP
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let leaf = chain.first {
            let der = SecCertificateCopyData(leaf) as Data
            let fp = FerryCrypto.sha256Hex(der)
            lock.lock()
            capturedFP = fp
            lock.unlock()
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onBytesSent?(totalBytesSent, totalBytesExpectedToSend)
    }
}

public struct FerryUploadFile {
    public let url: URL
    public let filename: String
    public let size: UInt64

    public init(url: URL, filename: String, size: UInt64) {
        self.url = url
        self.filename = filename
        self.size = size
    }
}

public final class FerryClient {
    private let host: String
    private let port: UInt16
    private let deviceID: String
    private let fleetKey: FleetKey?
    private let delegate = FingerprintSessionDelegate()
    private let session: URLSession
    private let stateLock = NSLock()
    private var isCancelledFlag = false

    public init(
        host: String,
        port: UInt16,
        deviceID: String,
        fleetKey: FleetKey?,
        timeout: TimeInterval = 5,
        resourceTimeout: TimeInterval = 3600
    ) {
        self.host = host
        self.port = port
        self.deviceID = deviceID
        self.fleetKey = fleetKey
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = resourceTimeout
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false
        cfg.networkServiceType = .responsiveData
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func cancel() {
        stateLock.lock()
        isCancelledFlag = true
        stateLock.unlock()
        session.invalidateAndCancel()
    }

    private var cancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isCancelledFlag || Task.isCancelled
    }

    private func makeURL(_ pathAndQuery: String) throws -> URL {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        guard let url = URL(string: "https://\(hostPart):\(port)\(pathAndQuery)") else {
            throw FerryClientError.invalidURL
        }
        return url
    }

    private func applyAuth(
        to req: inout URLRequest,
        method: String,
        path: String,
        serverCertFP: String?,
        uploadToken: String? = nil
    ) {
        req.setValue(deviceID, forHTTPHeaderField: "X-Ferry-Device-Id")
        if let tok = uploadToken {
            req.setValue(tok, forHTTPHeaderField: "X-Ferry-Upload-Token")
        }
        if let fk = fleetKey, let fp = serverCertFP {
            let ts = UInt64(Date().timeIntervalSince1970)
            let nonce = FerryCrypto.randomHex(16)
            let auth = fk.clientAuth(
                serverCertFP: fp,
                method: method,
                path: path,
                deviceID: deviceID,
                timestamp: ts,
                nonce: nonce
            )
            req.setValue(String(ts), forHTTPHeaderField: "X-Ferry-Timestamp")
            req.setValue(nonce, forHTTPHeaderField: "X-Ferry-Nonce")
            req.setValue(auth, forHTTPHeaderField: "X-Ferry-Auth")
        }
    }

    private func decodeOrThrow<T: Decodable>(_ type: T.Type, data: Data, response: URLResponse) throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw FerryClientError.unexpectedResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let msg: String
            if let err = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                msg = err.error
            } else {
                msg = "HTTP \(http.statusCode)"
            }
            if http.statusCode == 403 && (msg.lowercased().contains("fleet") || msg.lowercased().contains("paired")) {
                throw FerryClientError.pairingRequired(msg)
            }
            throw FerryClientError.serverError(http.statusCode, msg)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// Probes /v2/info, capturing serverCertFP on the TLS connection and verifying fleet proof.
    public func getInfo() async throws -> (info: InfoResponse, fleetVerified: Bool, certFP: String) {
        let nonce = FerryCrypto.randomHex(16)
        let url = try makeURL("/v2/info?nonce=\(nonce)")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(deviceID, forHTTPHeaderField: "X-Ferry-Device-Id")

        let (data, resp) = try await session.data(for: req)
        let info = try decodeOrThrow(InfoResponse.self, data: data, response: resp)
        guard info.version == FerryConstants.protocolVersion else {
            throw FerryClientError.protocolMismatch(info.version)
        }
        guard let observedFP = delegate.serverCertFP else {
            throw FerryClientError.missingCertFingerprint
        }
        guard observedFP == info.certFP else {
            throw FerryClientError.fingerprintMismatch
        }
        let verified: Bool
        if let fk = fleetKey, let proof = info.serverProof {
            verified = fk.verifyServerProof(
                serverCertFP: observedFP,
                deviceID: info.deviceID,
                nonce: nonce,
                proofHex: proof
            )
        } else {
            verified = false
        }
        return (info, verified, observedFP)
    }

    private func ensureCertFP() async throws -> String {
        if let fp = delegate.serverCertFP { return fp }
        let (_, _, fp) = try await getInfo()
        return fp
    }

    private func waitForApproval(
        transferID: String,
        statusToken: String?,
        pollAfterMs: UInt64,
        serverCertFP: String
    ) async throws -> TransferStatusResponse {
        let intervalNs = UInt64(min(2000, max(250, pollAfterMs))) * 1_000_000
        let deadline = Date().addingTimeInterval(125)
        let statusPath = "/v2/transfers/\(transferID)/status"
        while true {
            if cancelled { throw FerryClientError.cancelled }
            try await Task.sleep(nanoseconds: intervalNs)
            if cancelled { throw FerryClientError.cancelled }
            var req = URLRequest(url: try makeURL(statusPath))
            req.httpMethod = "GET"
            applyAuth(to: &req, method: "GET", path: statusPath, serverCertFP: serverCertFP, uploadToken: statusToken)
            let (data, resp) = try await session.data(for: req)
            let status = try decodeOrThrow(TransferStatusResponse.self, data: data, response: resp)
            switch status.status {
            case "pending":
                if Date() >= deadline {
                    throw FerryClientError.approvalTimedOut
                }
            case "accepted", "completed":
                return status
            case "rejected":
                throw FerryClientError.declined
            default:
                throw FerryClientError.unexpectedResponse
            }
        }
    }

    public func sendText(
        senderName: String,
        text: String,
        destination: FerryDestination = .inbox,
        save: Bool = false,
        onWaitingForApproval: (() -> Void)? = nil
    ) async throws -> TextSendResult {
        do {
            let fp = try await ensureCertFP()
            let offer = OfferRequest(
                senderName: senderName,
                destination: destination,
                kind: .text,
                text: text,
                save: save
            )
            var req = URLRequest(url: try makeURL("/v2/offers"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(offer)
            applyAuth(to: &req, method: "POST", path: "/v2/offers", serverCertFP: fp)

            let (data, resp) = try await session.data(for: req)
            let result = try decodeOrThrow(OfferResponse.self, data: data, response: resp)
            if result.status == "completed" {
                return TextSendResult(clipboard: result.clipboard ?? false, savedAs: result.savedAs, receivedFleetToken: nil)
            }
            if result.status == "pending", let tid = result.transferID {
                onWaitingForApproval?()
                let approved = try await waitForApproval(
                    transferID: tid,
                    statusToken: result.statusToken,
                    pollAfterMs: result.pollAfterMs ?? 500,
                    serverCertFP: fp
                )
                return TextSendResult(
                    clipboard: approved.clipboard ?? false,
                    savedAs: approved.savedAs,
                    receivedFleetToken: approved.fleetToken
                )
            }
            throw FerryClientError.serverError(403, "Transfer could not be completed")
        } catch is CancellationError {
            throw FerryClientError.cancelled
        } catch let urlErr as URLError where urlErr.code == .cancelled || cancelled {
            throw FerryClientError.cancelled
        }
    }

    public func sendFiles(
        senderName: String,
        files: [FerryUploadFile],
        destination: FerryDestination = .inbox,
        onWaitingForApproval: (() -> Void)? = nil,
        onProgress: ((TransferProgress) -> Void)? = nil
    ) async throws -> FilesSendResult {
        do {
            let fp = try await ensureCertFP()
            let totalBytes = files.reduce(Int64(0)) { $0 + Int64($1.size) }
            let offer = OfferRequest(
                senderName: senderName,
                destination: destination,
                kind: .files,
                items: files.map { OfferItem(path: $0.filename, size: $0.size) }
            )

            var offerReq = URLRequest(url: try makeURL("/v2/offers"))
            offerReq.httpMethod = "POST"
            offerReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            offerReq.httpBody = try JSONEncoder().encode(offer)
            applyAuth(to: &offerReq, method: "POST", path: "/v2/offers", serverCertFP: fp)

            let (offerData, offerResp) = try await session.data(for: offerReq)
            let accepted = try decodeOrThrow(OfferResponse.self, data: offerData, response: offerResp)

            let transferID: String
            let uploadToken: String
            var receivedFleetToken: String?

            if accepted.status == "accepted", let tid = accepted.transferID, let tok = accepted.uploadToken {
                transferID = tid
                uploadToken = tok
            } else if accepted.status == "pending", let tid = accepted.transferID {
                onWaitingForApproval?()
                let approved = try await waitForApproval(
                    transferID: tid,
                    statusToken: accepted.statusToken,
                    pollAfterMs: accepted.pollAfterMs ?? 500,
                    serverCertFP: fp
                )
                guard let tok = approved.uploadToken else {
                    throw FerryClientError.unexpectedResponse
                }
                transferID = tid
                uploadToken = tok
                receivedFleetToken = approved.fleetToken
            } else {
                throw FerryClientError.serverError(403, "Transfer was not accepted")
            }

            var committedItems: [CommitItem] = []
            var completedBytes: Int64 = 0
            var totalWireSeconds: TimeInterval = 0

            do {
                for (idx, file) in files.enumerated() {
                    if cancelled { throw FerryClientError.cancelled }
                    onProgress?(TransferProgress(
                        currentFile: "Preparing \(file.filename)…",
                        bytesSent: completedBytes,
                        totalBytes: totalBytes,
                        bytesPerSecond: 0,
                        itemIndex: idx,
                        totalItems: files.count
                    ))
                    let fileURL = file.url
                    let (localSHA, verifiedSize) = try await Task.detached(priority: .userInitiated) {
                        try FerryCrypto.sha256File(url: fileURL)
                    }.value
                    if cancelled { throw FerryClientError.cancelled }
                    let itemPath = "/v2/transfers/\(transferID)/items/\(idx)"
                    var putReq = URLRequest(url: try makeURL(itemPath))
                    putReq.httpMethod = "PUT"
                    putReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    putReq.setValue(String(verifiedSize), forHTTPHeaderField: "Content-Length")
                    applyAuth(to: &putReq, method: "PUT", path: itemPath, serverCertFP: fp, uploadToken: uploadToken)

                    // Start timing after SHA-256 preparation so speed reflects true network throughput.
                    let itemStart = Date()
                    let baseCompleted = completedBytes
                    let progressLock = NSLock()
                    var lastEmit = Date.distantPast
                    var windowStart = itemStart
                    var windowBytes: Int64 = 0
                    var smoothedBps: Double = 0

                    delegate.onBytesSent = { sent, _ in
                        let now = Date()
                        progressLock.lock()
                        let shouldEmit = now.timeIntervalSince(lastEmit) >= 0.10 || sent >= Int64(verifiedSize)
                        let bps: Double
                        if shouldEmit {
                            lastEmit = now
                            let dt = now.timeIntervalSince(windowStart)
                            if dt >= 0.35 {
                                let delta = max(0, sent - windowBytes)
                                let inst = Double(delta) / dt
                                smoothedBps = smoothedBps == 0 ? inst : (smoothedBps * 0.3 + inst * 0.7)
                                windowStart = now
                                windowBytes = sent
                            }
                            if smoothedBps > 0 {
                                bps = smoothedBps
                            } else {
                                let elapsed = max(0.05, now.timeIntervalSince(itemStart))
                                bps = Double(sent) / elapsed
                            }
                        } else {
                            bps = 0
                        }
                        progressLock.unlock()
                        guard shouldEmit else { return }
                        let totalDone = baseCompleted + sent
                        onProgress?(TransferProgress(
                            currentFile: file.filename,
                            bytesSent: totalDone,
                            totalBytes: totalBytes,
                            bytesPerSecond: bps,
                            itemIndex: idx,
                            totalItems: files.count
                        ))
                    }
                    let (putData, putResp) = try await session.upload(for: putReq, fromFile: file.url)
                    delegate.onBytesSent = nil
                    totalWireSeconds += max(0.001, Date().timeIntervalSince(itemStart))
                    let receipt = try decodeOrThrow(ItemUploadResponse.self, data: putData, response: putResp)
                    guard receipt.index == idx, receipt.size == verifiedSize, receipt.sha256 == localSHA else {
                        throw FerryClientError.hashMismatch(file.filename)
                    }
                    completedBytes += Int64(verifiedSize)
                    let avgBps = Double(completedBytes) / max(0.05, totalWireSeconds)
                    onProgress?(TransferProgress(
                        currentFile: file.filename,
                        bytesSent: completedBytes,
                        totalBytes: totalBytes,
                        bytesPerSecond: avgBps,
                        itemIndex: idx + 1,
                        totalItems: files.count
                    ))
                    committedItems.append(CommitItem(index: idx, sha256: localSHA))
                }
            } catch {
                // Best-effort remote cleanup using a fresh tiny session if our main session was cancelled
                await sendCancelCleanup(transferID: transferID, uploadToken: uploadToken, serverCertFP: fp)
                throw error
            }

            let commitPath = "/v2/transfers/\(transferID)/commit"
            var commitReq = URLRequest(url: try makeURL(commitPath))
            commitReq.httpMethod = "POST"
            commitReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            commitReq.httpBody = try JSONEncoder().encode(CommitRequest(items: committedItems))
            applyAuth(to: &commitReq, method: "POST", path: commitPath, serverCertFP: fp, uploadToken: uploadToken)

            let (commitData, commitResp) = try await session.data(for: commitReq)
            let commit = try decodeOrThrow(CommitResponse.self, data: commitData, response: commitResp)
            return FilesSendResult(saved: commit.saved, receivedFleetToken: receivedFleetToken)
        } catch is CancellationError {
            throw FerryClientError.cancelled
        } catch let urlErr as URLError where urlErr.code == .cancelled || cancelled {
            throw FerryClientError.cancelled
        }
    }

    private func sendCancelCleanup(transferID: String, uploadToken: String, serverCertFP: String) async {
        let cancelPath = "/v2/transfers/\(transferID)"
        guard let url = try? makeURL(cancelPath) else { return }
        let cleanupClient = FerryClient(host: host, port: port, deviceID: deviceID, fleetKey: fleetKey, timeout: 3)
        var delReq = URLRequest(url: url)
        delReq.httpMethod = "DELETE"
        cleanupClient.applyAuth(to: &delReq, method: "DELETE", path: cancelPath, serverCertFP: serverCertFP, uploadToken: uploadToken)
        _ = try? await cleanupClient.session.data(for: delReq)
    }

    public func joinViaPin(myName: String, pin: String) async throws -> FleetKey {
        let fp = try await ensureCertFP()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPubHex = clientPriv.publicKey.rawRepresentation.hexString

        var startReq = URLRequest(url: try makeURL("/v2/join/start"))
        startReq.httpMethod = "POST"
        startReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        startReq.httpBody = try JSONEncoder().encode(JoinStartRequest(
            deviceID: deviceID,
            name: myName,
            clientEphemeralPub: clientPubHex
        ))
        let (startData, startResp) = try await session.data(for: startReq)
        let start = try decodeOrThrow(JoinStartResponse.self, data: startData, response: startResp)

        guard let serverPubData = Data(hex: start.serverEphemeralPub),
              let saltData = Data(hex: start.salt) else {
            throw FerryCryptoError.invalidHex
        }
        let serverPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPubData)
        let shared = try clientPriv.sharedSecretFromKeyAgreement(with: serverPub)
        let sharedBytes = shared.withUnsafeBytes { Data($0) }

        let (macKey, aeadKey) = try FerryCrypto.deriveJoinKeys(
            sharedSecret: sharedBytes,
            pin: pin,
            salt: saltData,
            serverCertFP: fp,
            sessionID: start.sessionID
        )

        var finishReq = URLRequest(url: try makeURL("/v2/join/finish"))
        finishReq.httpMethod = "POST"
        finishReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        finishReq.httpBody = try JSONEncoder().encode(JoinFinishRequest(
            sessionID: start.sessionID,
            clientMac: FerryCrypto.macJoin(macKey: macKey, label: "client")
        ))
        let (finishData, finishResp) = try await session.data(for: finishReq)
        let finish = try decodeOrThrow(JoinFinishResponse.self, data: finishData, response: finishResp)

        let expectedServerMac = FerryCrypto.macJoin(macKey: macKey, label: "server")
        guard FerryCrypto.constantTimeEqualHex(expectedServerMac, finish.serverMac) else {
            throw FerryCryptoError.decryptionFailed
        }
        let fleetKey = try FerryCrypto.decryptFleetKey(
            aeadKey: aeadKey,
            nonceHex: finish.nonce,
            ciphertextHex: finish.ciphertext,
            serverCertFP: fp,
            sessionID: start.sessionID
        )
        guard fleetKey.fleetID == finish.fleetID else {
            throw FerryCryptoError.decryptionFailed
        }
        return fleetKey
    }

    public func getFleetPeers() async throws -> FleetPeersResponse {
        let fp = try await ensureCertFP()
        var req = URLRequest(url: try makeURL("/v2/fleet/peers"))
        req.httpMethod = "GET"
        applyAuth(to: &req, method: "GET", path: "/v2/fleet/peers", serverCertFP: fp)
        let (data, resp) = try await session.data(for: req)
        return try decodeOrThrow(FleetPeersResponse.self, data: data, response: resp)
    }

    public func syncFleetPeers(_ peers: [FleetPeerInfo]) async throws -> FleetPeersResponse {
        let fp = try await ensureCertFP()
        var req = URLRequest(url: try makeURL("/v2/fleet/peers"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(FleetPeersSyncRequest(peers: peers))
        applyAuth(to: &req, method: "POST", path: "/v2/fleet/peers", serverCertFP: fp)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 405 {
            return try await getFleetPeers()
        }
        return try decodeOrThrow(FleetPeersResponse.self, data: data, response: resp)
    }

    // MARK: - Fleet Hub Buffer Client (/v2/hub/...)

    public func sendTextViaHub(
        targetDeviceID: String,
        targetName: String,
        senderName: String,
        text: String,
        destination: FerryDestination = .inbox,
        save: Bool = false
    ) async throws -> HubOfferResponse {
        do {
            let fp = try await ensureCertFP()
            let offer = HubOfferRequest(
                targetDeviceID: targetDeviceID,
                targetName: targetName,
                senderName: senderName,
                destination: destination,
                kind: .text,
                text: text,
                save: save
            )
            var req = URLRequest(url: try makeURL("/v2/hub/offers"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(offer)
            applyAuth(to: &req, method: "POST", path: "/v2/hub/offers", serverCertFP: fp)
            let (data, resp) = try await session.data(for: req)
            return try decodeOrThrow(HubOfferResponse.self, data: data, response: resp)
        } catch is CancellationError {
            throw FerryClientError.cancelled
        } catch let urlErr as URLError where urlErr.code == .cancelled || cancelled {
            throw FerryClientError.cancelled
        }
    }

    public func sendFilesViaHub(
        targetDeviceID: String,
        targetName: String,
        senderName: String,
        files: [FerryUploadFile],
        destination: FerryDestination = .inbox,
        onProgress: ((TransferProgress) -> Void)? = nil
    ) async throws -> HubCommitResponse {
        do {
            let fp = try await ensureCertFP()
            let totalBytes = files.reduce(Int64(0)) { $0 + Int64($1.size) }
            let offer = HubOfferRequest(
                targetDeviceID: targetDeviceID,
                targetName: targetName,
                senderName: senderName,
                destination: destination,
                kind: .files,
                items: files.map { OfferItem(path: $0.filename, size: $0.size) }
            )
            var offerReq = URLRequest(url: try makeURL("/v2/hub/offers"))
            offerReq.httpMethod = "POST"
            offerReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            offerReq.httpBody = try JSONEncoder().encode(offer)
            applyAuth(to: &offerReq, method: "POST", path: "/v2/hub/offers", serverCertFP: fp)

            let (offerData, offerResp) = try await session.data(for: offerReq)
            let accepted = try decodeOrThrow(HubOfferResponse.self, data: offerData, response: offerResp)
            guard accepted.status == "accepted", let uploadToken = accepted.uploadToken else {
                throw FerryClientError.serverError(403, "Hub did not accept buffered upload")
            }
            let bundleID = accepted.bundleID

            var committedItems: [CommitItem] = []
            var completedBytes: Int64 = 0
            var totalWireSeconds: TimeInterval = 0

            do {
                for (idx, file) in files.enumerated() {
                    if cancelled { throw FerryClientError.cancelled }
                    onProgress?(TransferProgress(
                        currentFile: "Preparing \(file.filename)…",
                        bytesSent: completedBytes,
                        totalBytes: totalBytes,
                        bytesPerSecond: 0,
                        itemIndex: idx,
                        totalItems: files.count
                    ))
                    let fileURL = file.url
                    let (localSHA, verifiedSize) = try await Task.detached(priority: .userInitiated) {
                        try FerryCrypto.sha256File(url: fileURL)
                    }.value
                    if cancelled { throw FerryClientError.cancelled }
                    let itemPath = "/v2/hub/bundles/\(bundleID)/items/\(idx)"
                    var putReq = URLRequest(url: try makeURL(itemPath))
                    putReq.httpMethod = "PUT"
                    putReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    putReq.setValue(String(verifiedSize), forHTTPHeaderField: "Content-Length")
                    applyAuth(to: &putReq, method: "PUT", path: itemPath, serverCertFP: fp, uploadToken: uploadToken)

                    let itemStart = Date()
                    let baseCompleted = completedBytes
                    let progressLock = NSLock()
                    var lastEmit = Date.distantPast
                    var windowStart = itemStart
                    var windowBytes: Int64 = 0
                    var smoothedBps: Double = 0

                    delegate.onBytesSent = { sent, _ in
                        let now = Date()
                        progressLock.lock()
                        let shouldEmit = now.timeIntervalSince(lastEmit) >= 0.10 || sent >= Int64(verifiedSize)
                        let bps: Double
                        if shouldEmit {
                            lastEmit = now
                            let dt = now.timeIntervalSince(windowStart)
                            if dt >= 0.35 {
                                let delta = max(0, sent - windowBytes)
                                let inst = Double(delta) / dt
                                smoothedBps = smoothedBps == 0 ? inst : (smoothedBps * 0.3 + inst * 0.7)
                                windowStart = now
                                windowBytes = sent
                            }
                            if smoothedBps > 0 {
                                bps = smoothedBps
                            } else {
                                let elapsed = max(0.05, now.timeIntervalSince(itemStart))
                                bps = Double(sent) / elapsed
                            }
                        } else {
                            bps = 0
                        }
                        progressLock.unlock()
                        guard shouldEmit else { return }
                        onProgress?(TransferProgress(
                            currentFile: file.filename,
                            bytesSent: baseCompleted + sent,
                            totalBytes: totalBytes,
                            bytesPerSecond: bps,
                            itemIndex: idx,
                            totalItems: files.count
                        ))
                    }
                    let (putData, putResp) = try await session.upload(for: putReq, fromFile: file.url)
                    delegate.onBytesSent = nil
                    totalWireSeconds += max(0.001, Date().timeIntervalSince(itemStart))
                    let receipt = try decodeOrThrow(ItemUploadResponse.self, data: putData, response: putResp)
                    guard receipt.index == idx, receipt.size == verifiedSize, receipt.sha256 == localSHA else {
                        throw FerryClientError.hashMismatch(file.filename)
                    }
                    completedBytes += Int64(verifiedSize)
                    let avgBps = Double(completedBytes) / max(0.05, totalWireSeconds)
                    onProgress?(TransferProgress(
                        currentFile: file.filename,
                        bytesSent: completedBytes,
                        totalBytes: totalBytes,
                        bytesPerSecond: avgBps,
                        itemIndex: idx + 1,
                        totalItems: files.count
                    ))
                    committedItems.append(CommitItem(index: idx, sha256: localSHA))
                }
            } catch {
                await sendHubCancelCleanup(bundleID: bundleID, uploadToken: uploadToken, serverCertFP: fp)
                throw error
            }

            let commitPath = "/v2/hub/bundles/\(bundleID)/commit"
            var commitReq = URLRequest(url: try makeURL(commitPath))
            commitReq.httpMethod = "POST"
            commitReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            commitReq.httpBody = try JSONEncoder().encode(CommitRequest(items: committedItems))
            applyAuth(to: &commitReq, method: "POST", path: commitPath, serverCertFP: fp, uploadToken: uploadToken)

            let (commitData, commitResp) = try await session.data(for: commitReq)
            return try decodeOrThrow(HubCommitResponse.self, data: commitData, response: commitResp)
        } catch is CancellationError {
            throw FerryClientError.cancelled
        } catch let urlErr as URLError where urlErr.code == .cancelled || cancelled {
            throw FerryClientError.cancelled
        }
    }

    private func sendHubCancelCleanup(bundleID: String, uploadToken: String, serverCertFP: String) async {
        let cancelPath = "/v2/hub/bundles/\(bundleID)"
        guard let url = try? makeURL(cancelPath) else { return }
        let cleanupClient = FerryClient(host: host, port: port, deviceID: deviceID, fleetKey: fleetKey, timeout: 3, resourceTimeout: 4)
        var delReq = URLRequest(url: url)
        delReq.httpMethod = "DELETE"
        cleanupClient.applyAuth(to: &delReq, method: "DELETE", path: cancelPath, serverCertFP: serverCertFP, uploadToken: uploadToken)
        _ = try? await cleanupClient.session.data(for: delReq)
    }

    public func getHubPending() async throws -> HubPendingResponse {
        let fp = try await ensureCertFP()
        var req = URLRequest(url: try makeURL("/v2/hub/pending"))
        req.httpMethod = "GET"
        applyAuth(to: &req, method: "GET", path: "/v2/hub/pending", serverCertFP: fp)
        let (data, resp) = try await session.data(for: req)
        return try decodeOrThrow(HubPendingResponse.self, data: data, response: resp)
    }

    public func downloadHubItem(bundleID: String, index: Int, expectedSHA256: String, to destinationURL: URL) async throws -> UInt64 {
        let fp = try await ensureCertFP()
        let path = "/v2/hub/bundles/\(bundleID)/items/\(index)"
        var req = URLRequest(url: try makeURL(path))
        req.httpMethod = "GET"
        applyAuth(to: &req, method: "GET", path: path, serverCertFP: fp)
        let (tmpURL, resp) = try await session.download(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tmpURL)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw FerryClientError.serverError(code, "Hub item download failed (HTTP \(code))")
        }
        let (actualSHA, size) = try await Task.detached(priority: .userInitiated) {
            try FerryCrypto.sha256File(url: tmpURL)
        }.value
        guard FerryCrypto.constantTimeEqualHex(actualSHA, expectedSHA256) else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw FerryClientError.hashMismatch("item \(index)")
        }
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tmpURL, to: destinationURL)
        return size
    }

    public func ackHubBundle(bundleID: String) async throws {
        let fp = try await ensureCertFP()
        let path = "/v2/hub/bundles/\(bundleID)/ack"
        var req = URLRequest(url: try makeURL(path))
        req.httpMethod = "POST"
        applyAuth(to: &req, method: "POST", path: path, serverCertFP: fp)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.error ?? "Hub ack failed"
            throw FerryClientError.serverError((resp as? HTTPURLResponse)?.statusCode ?? 500, msg)
        }
    }

    public func submitFleetJoinRequest(
        requestID: String,
        myName: String,
        clientPubHex: String
    ) async throws -> (response: FleetJoinRequestResponse, serverCertFP: String) {
        let fp = try await ensureCertFP()
        let payload = FleetJoinRequestPayload(
            requestID: requestID,
            deviceID: deviceID,
            name: myName,
            platform: "ios",
            clientEphemeralPub: clientPubHex
        )
        var req = URLRequest(url: try makeURL("/v2/fleet/join-request"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, resp) = try await session.data(for: req)
        let decoded = try decodeOrThrow(FleetJoinRequestResponse.self, data: data, response: resp)
        return (decoded, fp)
    }

    public func pollFleetJoinStatus(requestID: String, statusToken: String) async throws -> FleetJoinStatusResponse {
        let path = "/v2/fleet/join-request/\(requestID)/status"
        var req = URLRequest(url: try makeURL(path))
        req.httpMethod = "GET"
        req.setValue(deviceID, forHTTPHeaderField: "X-Ferry-Device-Id")
        req.setValue(statusToken, forHTTPHeaderField: "X-Ferry-Upload-Token")
        let (data, resp) = try await session.data(for: req)
        return try decodeOrThrow(FleetJoinStatusResponse.self, data: data, response: resp)
    }

    public func cancelFleetJoin(requestID: String, statusToken: String) async {
        let path = "/v2/fleet/join-request/\(requestID)"
        guard let url = try? makeURL(path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.setValue(deviceID, forHTTPHeaderField: "X-Ferry-Device-Id")
        req.setValue(statusToken, forHTTPHeaderField: "X-Ferry-Upload-Token")
        _ = try? await session.data(for: req)
    }

    public func decryptApprovedBundle(
        requestID: String,
        serverCertFP: String,
        clientPriv: Curve25519.KeyAgreement.PrivateKey,
        status: FleetJoinStatusResponse
    ) throws -> FleetBundle {
        guard let sPubHex = status.serverEphemeralPub,
              let sPubData = Data(hex: sPubHex),
              let saltHex = status.salt,
              let saltData = Data(hex: saltHex),
              let nonceHex = status.nonce,
              let ctHex = status.ciphertext else {
            throw FerryCryptoError.decryptionFailed
        }
        let serverPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: sPubData)
        let shared = try clientPriv.sharedSecretFromKeyAgreement(with: serverPub)
        let sharedBytes = shared.withUnsafeBytes { Data($0) }
        let aeadKey = FerryCrypto.deriveFleetApproveKey(
            sharedSecret: sharedBytes,
            salt: saltData,
            serverCertFP: serverCertFP,
            requestID: requestID
        )
        let pt = try FerryCrypto.decryptFleetBundle(
            aeadKey: aeadKey,
            nonceHex: nonceHex,
            ciphertextHex: ctHex,
            serverCertFP: serverCertFP,
            requestID: requestID
        )
        return try JSONDecoder().decode(FleetBundle.self, from: pt)
    }
}
