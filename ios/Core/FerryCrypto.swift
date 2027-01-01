import CryptoKit
import Foundation
import Security

public enum FerryCryptoError: LocalizedError {
    case invalidToken(String)
    case invalidPin
    case invalidHex
    case decryptionFailed
    case randomFailure

    public var errorDescription: String? {
        switch self {
        case .invalidToken(let msg): return msg
        case .invalidPin: return "PIN must be 6 digits"
        case .invalidHex: return "Invalid cryptographic hex data"
        case .decryptionFailed: return "Wrong PIN or corrupted key payload"
        case .randomFailure: return "Secure random generation failed"
        }
    }
}

public extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        self = bytes
    }

    var base64URLNoPad: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLNoPad: String) {
        var s = base64URLNoPad
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 {
            s += String(repeating: "=", count: 4 - rem)
        }
        self.init(base64Encoded: s)
    }
}

public struct FleetKey: Equatable {
    public let rawBytes: Data

    public init(rawBytes: Data) throws {
        guard rawBytes.count == 32 else {
            throw FerryCryptoError.invalidToken("Fleet key must be 32 bytes")
        }
        self.rawBytes = rawBytes
    }

    public static func generate() throws -> FleetKey {
        try FleetKey(rawBytes: FerryCrypto.randomBytes(32))
    }

    public static func fromHex(_ hex: String) throws -> FleetKey {
        guard let d = Data(hex: hex) else { throw FerryCryptoError.invalidHex }
        return try FleetKey(rawBytes: d)
    }

    public var hex: String { rawBytes.hexString }

    public var fleetID: String {
        var hasher = SHA256()
        hasher.update(data: Data("ferry-fleet-id-v2".utf8))
        hasher.update(data: rawBytes)
        let digest = Data(hasher.finalize())
        return digest.prefix(16).hexString
    }

    public var fleetIDPrefix: String {
        String(fleetID.prefix(16))
    }

    public var token: String {
        "ferry://join?v=2&k=\(rawBytes.base64URLNoPad)"
    }

    public static func fromToken(_ input: String) throws -> FleetKey {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded: String
        if trimmed.hasPrefix("ferry://join?") {
            let query = String(trimmed.dropFirst("ferry://join?".count))
            var keyVal: String?
            for part in query.split(separator: "&") {
                let kv = part.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                if kv[0] == "v" && kv[1] != "2" {
                    throw FerryCryptoError.invalidToken("Unsupported Ferry token version \(kv[1])")
                }
                if kv[0] == "k" {
                    keyVal = String(kv[1])
                }
            }
            guard let found = keyVal else {
                throw FerryCryptoError.invalidToken("Missing 'k' parameter in Ferry token")
            }
            encoded = found
        } else {
            encoded = trimmed
        }
        guard let raw = Data(base64URLNoPad: encoded), raw.count == 32 else {
            throw FerryCryptoError.invalidToken("Invalid Ferry join token")
        }
        return try FleetKey(rawBytes: raw)
    }

    public func serverProof(serverCertFP: String, deviceID: String, nonce: String) -> String {
        let key = SymmetricKey(data: rawBytes)
        let msg = "ferry-v2-server|\(serverCertFP)|\(deviceID)|\(nonce)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        return Data(mac).hexString
    }

    public func verifyServerProof(
        serverCertFP: String,
        deviceID: String,
        nonce: String,
        proofHex: String
    ) -> Bool {
        let expected = serverProof(serverCertFP: serverCertFP, deviceID: deviceID, nonce: nonce)
        return FerryCrypto.constantTimeEqualHex(expected, proofHex)
    }

    public func clientAuth(
        serverCertFP: String,
        method: String,
        path: String,
        deviceID: String,
        timestamp: UInt64,
        nonce: String
    ) -> String {
        let key = SymmetricKey(data: rawBytes)
        let msg = "ferry-v2-client|\(serverCertFP)|\(method)|\(path)|\(deviceID)|\(timestamp)|\(nonce)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        return Data(mac).hexString
    }

    public func verifyClientAuth(
        serverCertFP: String,
        method: String,
        path: String,
        deviceID: String,
        timestamp: UInt64,
        nonce: String,
        authHex: String
    ) -> Bool {
        let expected = clientAuth(
            serverCertFP: serverCertFP,
            method: method,
            path: path,
            deviceID: deviceID,
            timestamp: timestamp,
            nonce: nonce
        )
        return FerryCrypto.constantTimeEqualHex(expected, authHex)
    }
}

public enum FerryCrypto {
    public static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let rc = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        guard rc == errSecSuccess else { throw FerryCryptoError.randomFailure }
        return bytes
    }

    public static func randomHex(_ byteCount: Int) -> String {
        (try? randomBytes(byteCount).hexString) ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    public static func randomPin() -> String {
        let bytes = (try? randomBytes(4)) ?? Data([1, 2, 3, 4])
        let val = bytes.withUnsafeBytes { $0.load(as: UInt32.self) } % 1_000_000
        return String(format: "%06u", val)
    }

    public static func normalizePin(_ input: String) throws -> String {
        let digits = input.filter(\.isASCII).filter(\.isNumber)
        guard digits.count == 6 else { throw FerryCryptoError.invalidPin }
        return digits
    }

    public static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).hexString
    }

    /// Streams a file through SHA-256 using POSIX read() into a single reused 64 KiB buffer
    /// (zero Objective-C/autorelease allocations; constant O(1) RAM for multi-GB files).
    public static func sha256File(url: URL) throws -> (hex: String, size: UInt64) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Cannot open \(url.lastPathComponent) for reading"]
            )
        }
        defer { close(fd) }

        var hasher = SHA256()
        var total: UInt64 = 0
        let bufSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufSize)

        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, bufSize)
            }
            if n > 0 {
                buffer.withUnsafeBytes { raw in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
                }
                total += UInt64(n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: "Error reading \(url.lastPathComponent)"]
                )
            }
        }
        return (Data(hasher.finalize()).hexString, total)
    }

    public static func constantTimeEqualHex(_ a: String, _ b: String) -> Bool {
        guard let da = Data(hex: a), let db = Data(hex: b), da.count == db.count else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<da.count {
            diff |= da[i] ^ db[i]
        }
        return diff == 0
    }

    public static func deriveJoinKeys(
        sharedSecret: Data,
        pin: String,
        salt: Data,
        serverCertFP: String,
        sessionID: String
    ) throws -> (macKey: Data, aeadKey: Data) {
        let cleanPin = try normalizePin(pin)
        var ikm = Data(capacity: sharedSecret.count + cleanPin.utf8.count)
        ikm.append(sharedSecret)
        ikm.append(Data(cleanPin.utf8))
        let info = Data("ferry-v2-join|\(serverCertFP)|\(sessionID)".utf8)
        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: 64
        )
        let okmData = okm.withUnsafeBytes { Data($0) }
        return (Data(okmData.prefix(32)), Data(okmData.suffix(32)))
    }

    public static func macJoin(macKey: Data, label: String) -> String {
        let key = SymmetricKey(data: macKey)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key)
        return Data(mac).hexString
    }

    public static func joinSafetyCode(clientPubHex: String, fleetID: String) -> String {
        let digest = Data(SHA256.hash(data: Data("ferry-v2-join-code|\(clientPubHex)|\(fleetID)".utf8)))
        let val = (UInt32(digest[0]) << 24) | (UInt32(digest[1]) << 16) | (UInt32(digest[2]) << 8) | UInt32(digest[3])
        return String(format: "%04u", val % 10_000)
    }

    public static func deriveFleetApproveKey(
        sharedSecret: Data,
        salt: Data,
        serverCertFP: String,
        requestID: String
    ) -> Data {
        let info = Data("ferry-v2-fleet-approve|\(serverCertFP)|\(requestID)".utf8)
        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
        return okm.withUnsafeBytes { Data($0) }
    }

    public static func encryptFleetBundle(
        aeadKey: Data,
        plaintext: Data,
        serverCertFP: String,
        requestID: String
    ) throws -> (nonceHex: String, ciphertextHex: String) {
        let nonceBytes = try randomBytes(12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let aad = Data("ferry-v2-fleet-bundle|\(serverCertFP)|\(requestID)".utf8)
        let sealed = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: aeadKey),
            nonce: nonce,
            authenticating: aad
        )
        var combined = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return (nonceBytes.hexString, combined.hexString)
    }

    public static func decryptFleetBundle(
        aeadKey: Data,
        nonceHex: String,
        ciphertextHex: String,
        serverCertFP: String,
        requestID: String
    ) throws -> Data {
        guard let nonceBytes = Data(hex: nonceHex), nonceBytes.count == 12,
              let combined = Data(hex: ciphertextHex), combined.count > 16 else {
            throw FerryCryptoError.decryptionFailed
        }
        let ct = combined.prefix(combined.count - 16)
        let tag = combined.suffix(16)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let aad = Data("ferry-v2-fleet-bundle|\(serverCertFP)|\(requestID)".utf8)
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: aeadKey), authenticating: aad)
        } catch {
            throw FerryCryptoError.decryptionFailed
        }
    }

    public static func encryptFleetKey(
        aeadKey: Data,
        fleetKey: FleetKey,
        serverCertFP: String,
        sessionID: String
    ) throws -> (nonceHex: String, ciphertextHex: String) {
        let nonceBytes = try randomBytes(12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let aad = Data("ferry-v2-fleet|\(serverCertFP)|\(sessionID)".utf8)
        let sealed = try AES.GCM.seal(
            fleetKey.rawBytes,
            using: SymmetricKey(data: aeadKey),
            nonce: nonce,
            authenticating: aad
        )
        // Rust aes_gcm appends the 16-byte authentication tag to ciphertext.
        var combined = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return (nonceBytes.hexString, combined.hexString)
    }

    public static func decryptFleetKey(
        aeadKey: Data,
        nonceHex: String,
        ciphertextHex: String,
        serverCertFP: String,
        sessionID: String
    ) throws -> FleetKey {
        guard let nonceBytes = Data(hex: nonceHex), nonceBytes.count == 12,
              let combined = Data(hex: ciphertextHex), combined.count > 16 else {
            throw FerryCryptoError.decryptionFailed
        }
        let ct = combined.prefix(combined.count - 16)
        let tag = combined.suffix(16)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let aad = Data("ferry-v2-fleet|\(serverCertFP)|\(sessionID)".utf8)
        do {
            let pt = try AES.GCM.open(box, using: SymmetricKey(data: aeadKey), authenticating: aad)
            return try FleetKey(rawBytes: pt)
        } catch {
            throw FerryCryptoError.decryptionFailed
        }
    }
}
