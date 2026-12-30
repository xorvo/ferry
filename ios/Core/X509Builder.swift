import CryptoKit
import Foundation
import Security

/// Generates and caches a persistent ECDSA P-256 self-signed X.509 v3 certificate
/// and pairs it with its Keychain private key as a native SecIdentity for NWListener TLS 1.3.
public enum X509IdentityManager {
    private static let keyTag = Data("com.xorvo.ferry.tls.p256.v2".utf8)
    private static let certLabel = "com.xorvo.ferry.tls.cert.v2"

    public struct TLSIdentity {
        public let identity: SecIdentity
        public let certDER: Data
        public let certFP: String
    }

    public static func loadOrCreate(deviceID: String) throws -> TLSIdentity {
        if let existing = try? loadExisting() {
            return existing
        }
        // Clean any partial leftovers before generating fresh pair
        deleteExisting()

        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ],
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &cfError) else {
            throw cfError!.takeRetainedValue() as Error
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let pubExternal = SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data? else {
            throw cfError?.takeRetainedValue() as Error? ?? NSError(domain: "FerryX509", code: 1)
        }

        let certDER = try buildSelfSignedDER(
            commonName: "ferry-\(deviceID)",
            uncompressedPubKey: pubExternal,
            sign: { tbs in
                var signErr: Unmanaged<CFError>?
                guard let sig = SecKeyCreateSignature(
                    privateKey,
                    .ecdsaSignatureMessageX962SHA256,
                    tbs as CFData,
                    &signErr
                ) as Data? else {
                    throw signErr?.takeRetainedValue() as Error? ?? NSError(domain: "FerryX509", code: 2)
                }
                return sig
            }
        )

        guard let secCert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw NSError(domain: "FerryX509", code: 3, userInfo: [NSLocalizedDescriptionKey: "Generated invalid X.509 DER"])
        }
        let addCertQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: secCert,
            kSecAttrLabel as String: certLabel,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(addCertQuery as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw NSError(domain: "FerryX509", code: Int(status))
        }

        return try loadExisting()
    }

    private static func loadExisting() throws -> TLSIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: certLabel,
            kSecReturnRef as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let ref = result else {
            throw NSError(domain: "FerryX509", code: Int(status))
        }
        let secIdentity = ref as! SecIdentity
        var certRef: SecCertificate?
        guard SecIdentityCopyCertificate(secIdentity, &certRef) == errSecSuccess,
              let cert = certRef else {
            throw NSError(domain: "FerryX509", code: 4)
        }
        let der = SecCertificateCopyData(cert) as Data
        return TLSIdentity(identity: secIdentity, certDER: der, certFP: FerryCrypto.sha256Hex(der))
    }

    private static func deleteExisting() {
        let certQ: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel,
        ]
        SecItemDelete(certQ as CFDictionary)
        let keyQ: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
        ]
        SecItemDelete(keyQ as CFDictionary)
    }

    /// Pure ASN.1 DER builder for an ECDSA P-256 self-signed X.509 v3 certificate
    /// compatible with Apple SecCertificate/Network.framework and Rust rustls/webpki.
    public static func buildSelfSignedDER(
        commonName: String,
        uncompressedPubKey: Data,
        sign: (Data) throws -> Data
    ) throws -> Data {
        // Version [0] EXPLICIT INTEGER 2 (v3)
        let version = derExplicit(tag: 0xA0, derInteger(Data([0x02])))

        // Positive 16-byte random serial number
        var serialBytes = try FerryCrypto.randomBytes(16)
        serialBytes[0] &= 0x7F
        if serialBytes[0] == 0 { serialBytes[0] = 0x01 }
        let serial = derInteger(serialBytes)

        // SignatureAlgorithm: ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        let sigAlg = derSequence(derOID([1, 2, 840, 10045, 4, 3, 2]))

        // Issuer & Subject: CN=<commonName>
        let cnAttr = derSequence(derOID([2, 5, 4, 3]) + derUTF8String(commonName))
        let name = derSequence(derSet(cnAttr))

        // Validity: yesterday -> +10 years (UTCTime YYMMDDHHMMSSZ)
        let now = Date()
        let notBefore = now.addingTimeInterval(-86_400)
        let notAfter = now.addingTimeInterval(10 * 365 * 86_400)
        let validity = derSequence(derUTCTime(notBefore) + derUTCTime(notAfter))

        // SubjectPublicKeyInfo: ecPublicKey (1.2.840.10045.2.1) + prime256v1 (1.2.840.10045.3.1.7)
        let spkiAlg = derSequence(
            derOID([1, 2, 840, 10045, 2, 1]) + derOID([1, 2, 840, 10045, 3, 1, 7])
        )
        let spki = derSequence(spkiAlg + derBitString(uncompressedPubKey))

        // Extensions [3] EXPLICIT
        // 1. BasicConstraints (2.5.29.19): empty SEQUENCE (end-entity)
        let extBasic = derSequence(
            derOID([2, 5, 29, 19]) + derOctetString(derSequence(Data()))
        )
        // 2. SubjectAltName (2.5.29.17): DNS:ferry.local, DNS:localhost
        let sanValue = derSequence(
            derImplicit(tag: 0x82, Data("ferry.local".utf8)) +
            derImplicit(tag: 0x82, Data("localhost".utf8))
        )
        let extSAN = derSequence(derOID([2, 5, 29, 17]) + derOctetString(sanValue))
        // 3. ExtendedKeyUsage (2.5.29.37): serverAuth (1.3.6.1.5.5.7.3.1)
        let ekuValue = derSequence(derOID([1, 3, 6, 1, 5, 5, 7, 3, 1]))
        let extEKU = derSequence(derOID([2, 5, 29, 37]) + derOctetString(ekuValue))

        let extensions = derExplicit(tag: 0xA3, derSequence(extBasic + extSAN + extEKU))

        let tbs = derSequence(version + serial + sigAlg + name + validity + name + spki + extensions)
        let signature = try sign(tbs)
        return derSequence(tbs + sigAlg + derBitString(signature))
    }

    private static func derLength(_ len: Int) -> Data {
        if len < 0x80 {
            return Data([UInt8(len)])
        }
        var bytes: [UInt8] = []
        var n = len
        while n > 0 {
            bytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derTLV(tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derSequence(_ content: Data) -> Data { derTLV(tag: 0x30, content) }
    private static func derSet(_ content: Data) -> Data { derTLV(tag: 0x31, content) }
    private static func derOctetString(_ content: Data) -> Data { derTLV(tag: 0x04, content) }
    private static func derExplicit(tag: UInt8, _ content: Data) -> Data { derTLV(tag: tag, content) }
    private static func derImplicit(tag: UInt8, _ content: Data) -> Data { derTLV(tag: tag, content) }
    private static func derUTF8String(_ s: String) -> Data { derTLV(tag: 0x0C, Data(s.utf8)) }

    private static func derBitString(_ bits: Data) -> Data {
        var payload = Data([0x00])
        payload.append(bits)
        return derTLV(tag: 0x03, payload)
    }

    private static func derInteger(_ raw: Data) -> Data {
        var bytes = raw
        while bytes.count > 1 && bytes.first == 0x00 {
            bytes.removeFirst()
        }
        if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTLV(tag: 0x02, bytes)
    }

    private static func derOID(_ arcs: [UInt64]) -> Data {
        guard arcs.count >= 2 else { return Data() }
        var out = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var v = arc
            var enc: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                enc.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                v >>= 7
            }
            out.append(contentsOf: enc)
        }
        return derTLV(tag: 0x06, out)
    }

    private static func derUTCTime(_ date: Date) -> Data {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return derTLV(tag: 0x17, Data(fmt.string(from: date).utf8))
    }
}
