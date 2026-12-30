import CryptoKit
import Foundation
import Security

public enum FerryClientError: LocalizedError {
    case invalidURL
    case missingCertFingerprint
    case protocolMismatch(UInt8)
    case fingerprintMismatch
    case serverError(Int, String)
    case unexpectedResponse
    case hashMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid peer address"
        case .missingCertFingerprint: return "Could not verify peer TLS certificate"
        case .protocolMismatch(let v): return "Incompatible Ferry protocol version \(v)"
        case .fingerprintMismatch: return "Peer TLS certificate fingerprint mismatch"
        case .serverError(let code, let msg): return "Receiver (\(code)): \(msg)"
        case .unexpectedResponse: return "Unexpected response from receiver"
        case .hashMismatch(let name): return "SHA-256 verification failed for \(name)"
        }
    }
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

    public init(host: String, port: UInt16, deviceID: String, fleetKey: FleetKey?, timeout: TimeInterval = 5) {
        self.host = host
        self.port = port
        self.deviceID = deviceID
        self.fleetKey = fleetKey
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = 900
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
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
            if let err = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                throw FerryClientError.serverError(http.statusCode, err.error)
            }
            throw FerryClientError.serverError(http.statusCode, "HTTP \(http.statusCode)")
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

    public func sendText(
        senderName: String,
        text: String,
        destination: FerryDestination = .inbox,
        save: Bool = false
    ) async throws -> (clipboard: Bool, savedAs: String?) {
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
        guard result.status == "completed" else {
            throw FerryClientError.serverError(403, "Receiver requires approval (\(result.status))")
        }
        return (result.clipboard ?? false, result.savedAs)
    }

    public func sendFiles(
        senderName: String,
        files: [FerryUploadFile],
        destination: FerryDestination = .inbox,
        onProgress: ((TransferProgress) -> Void)? = nil
    ) async throws -> [SavedItem] {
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
        guard accepted.status == "accepted",
              let transferID = accepted.transferID,
              let uploadToken = accepted.uploadToken else {
            throw FerryClientError.serverError(403, "Transfer not accepted (\(accepted.status))")
        }

        var committedItems: [CommitItem] = []
        var completedBytes: Int64 = 0

        do {
            for (idx, file) in files.enumerated() {
                let (localSHA, verifiedSize) = try FerryCrypto.sha256File(url: file.url)
                let itemPath = "/v2/transfers/\(transferID)/items/\(idx)"
                var putReq = URLRequest(url: try makeURL(itemPath))
                putReq.httpMethod = "PUT"
                putReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                putReq.setValue(String(verifiedSize), forHTTPHeaderField: "Content-Length")
                applyAuth(to: &putReq, method: "PUT", path: itemPath, serverCertFP: fp, uploadToken: uploadToken)

                let baseCompleted = completedBytes
                delegate.onBytesSent = { sent, _ in
                    onProgress?(TransferProgress(
                        currentFile: file.filename,
                        bytesSent: baseCompleted + sent,
                        totalBytes: totalBytes,
                        itemIndex: idx,
                        totalItems: files.count
                    ))
                }
                let (putData, putResp) = try await session.upload(for: putReq, fromFile: file.url)
                delegate.onBytesSent = nil
                let receipt = try decodeOrThrow(ItemUploadResponse.self, data: putData, response: putResp)
                guard receipt.index == idx, receipt.size == verifiedSize, receipt.sha256 == localSHA else {
                    throw FerryClientError.hashMismatch(file.filename)
                }
                completedBytes += Int64(verifiedSize)
                onProgress?(TransferProgress(
                    currentFile: file.filename,
                    bytesSent: completedBytes,
                    totalBytes: totalBytes,
                    itemIndex: idx + 1,
                    totalItems: files.count
                ))
                committedItems.append(CommitItem(index: idx, sha256: localSHA))
            }
        } catch {
            let cancelPath = "/v2/transfers/\(transferID)"
            if let url = try? makeURL(cancelPath) {
                var delReq = URLRequest(url: url)
                delReq.httpMethod = "DELETE"
                applyAuth(to: &delReq, method: "DELETE", path: cancelPath, serverCertFP: fp, uploadToken: uploadToken)
                _ = try? await session.data(for: delReq)
            }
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
        return commit.saved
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
}
