package com.xorvo.ferry.core

import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.io.InputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class FerryCryptoException(message: String) : Exception(message)

class FleetKey private constructor(val rawBytes: ByteArray) {
    val hex: String
        get() = FerryCrypto.toHex(rawBytes)

    val fleetId: String
        get() {
            val md = MessageDigest.getInstance("SHA-256")
            md.update("ferry-fleet-id-v2".toByteArray(Charsets.UTF_8))
            md.update(rawBytes)
            return FerryCrypto.toHex(md.digest().copyOfRange(0, 16))
        }

    val fleetIdPrefix: String
        get() = fleetId.take(16)

    val token: String
        get() = "ferry://join?v=2&k=${FerryCrypto.base64UrlNoPadEncode(rawBytes)}"

    fun serverProof(serverCertFp: String, deviceId: String, nonce: String): String {
        val msg = "ferry-v2-server|$serverCertFp|$deviceId|$nonce"
        return FerryCrypto.hmacSha256Hex(rawBytes, msg.toByteArray(Charsets.UTF_8))
    }

    fun verifyServerProof(
        serverCertFp: String,
        deviceId: String,
        nonce: String,
        proofHex: String
    ): Boolean {
        val expected = serverProof(serverCertFp, deviceId, nonce)
        return FerryCrypto.constantTimeEqualHex(expected, proofHex)
    }

    fun clientAuth(
        serverCertFp: String,
        method: String,
        path: String,
        deviceId: String,
        timestampSec: Long,
        nonce: String
    ): String {
        val msg = "ferry-v2-client|$serverCertFp|$method|$path|$deviceId|$timestampSec|$nonce"
        return FerryCrypto.hmacSha256Hex(rawBytes, msg.toByteArray(Charsets.UTF_8))
    }

    fun verifyClientAuth(
        serverCertFp: String,
        method: String,
        path: String,
        deviceId: String,
        timestampSec: Long,
        nonce: String,
        authHex: String
    ): Boolean {
        val expected = clientAuth(serverCertFp, method, path, deviceId, timestampSec, nonce)
        return FerryCrypto.constantTimeEqualHex(expected, authHex)
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is FleetKey) return false
        return rawBytes.contentEquals(other.rawBytes)
    }

    override fun hashCode(): Int = rawBytes.contentHashCode()

    companion object {
        fun fromRaw(bytes: ByteArray): FleetKey {
            if (bytes.size != 32) throw FerryCryptoException("Fleet key must be 32 bytes")
            return FleetKey(bytes.copyOf())
        }

        fun generate(): FleetKey = FleetKey(FerryCrypto.randomBytes(32))

        fun fromHex(hex: String): FleetKey {
            val bytes = FerryCrypto.fromHex(hex) ?: throw FerryCryptoException("Invalid fleet key hex")
            return fromRaw(bytes)
        }

        fun fromToken(input: String): FleetKey {
            val trimmed = input.trim()
            val encoded = if (trimmed.startsWith("ferry://join?")) {
                val query = trimmed.removePrefix("ferry://join?")
                var found: String? = null
                for (part in query.split('&')) {
                    val idx = part.indexOf('=')
                    if (idx <= 0) continue
                    val k = part.substring(0, idx)
                    val v = part.substring(idx + 1)
                    if (k == "v" && v != "2") {
                        throw FerryCryptoException("Unsupported Ferry token version $v")
                    }
                    if (k == "k") {
                        found = v
                    }
                }
                found ?: throw FerryCryptoException("Missing 'k' parameter in Ferry token")
            } else {
                trimmed
            }
            val raw = FerryCrypto.base64UrlNoPadDecode(encoded)
                ?: throw FerryCryptoException("Invalid Ferry join token")
            if (raw.size != 32) throw FerryCryptoException("Invalid Ferry join token length")
            return FleetKey(raw)
        }
    }
}

object FerryCrypto {
    private val rng = SecureRandom()

    fun randomBytes(count: Int): ByteArray = ByteArray(count).also { rng.nextBytes(it) }

    fun randomHex(byteCount: Int): String = toHex(randomBytes(byteCount))

    fun randomPin(): String {
        val v = rng.nextInt(1_000_000)
        return String.format("%06d", v)
    }

    fun normalizePin(input: String): String {
        val digits = input.filter { it in '0'..'9' }
        if (digits.length != 6) throw FerryCryptoException("PIN must be 6 digits")
        return digits
    }

    fun generateEd25519Identity(): Pair<String, String> {
        val seed = randomBytes(32)
        val priv = Ed25519PrivateKeyParameters(seed, 0)
        val pub = priv.generatePublicKey().encoded
        val deviceId = toHex(sha256(pub).copyOfRange(0, 16))
        return deviceId to toHex(seed)
    }

    fun generateX25519KeyPair(): Pair<X25519PrivateKeyParameters, ByteArray> {
        val priv = X25519PrivateKeyParameters(rng)
        return priv to priv.generatePublicKey().encoded
    }

    fun x25519SharedSecret(priv: X25519PrivateKeyParameters, peerPubBytes: ByteArray): ByteArray {
        if (peerPubBytes.size != 32) throw FerryCryptoException("Invalid X25519 public key length")
        val peerPub = X25519PublicKeyParameters(peerPubBytes, 0)
        val shared = ByteArray(32)
        priv.generateSecret(peerPub, shared, 0)
        return shared
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    fun sha256Hex(data: ByteArray): String = toHex(sha256(data))

    fun sha256Stream(input: InputStream): Pair<String, Long> {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            val n = input.read(buf)
            if (n <= 0) break
            md.update(buf, 0, n)
            total += n
        }
        return toHex(md.digest()) to total
    }

    fun hmacSha256Hex(key: ByteArray, message: ByteArray): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return toHex(mac.doFinal(message))
    }

    fun constantTimeEqualHex(a: String, b: String): Boolean {
        val da = fromHex(a) ?: return false
        val db = fromHex(b) ?: return false
        if (da.size != db.size) return false
        var diff = 0
        for (i in da.indices) {
            diff = diff or (da[i].toInt() xor db[i].toInt())
        }
        return diff == 0
    }

    fun deriveJoinKeys(
        sharedSecret: ByteArray,
        pin: String,
        salt: ByteArray,
        serverCertFp: String,
        sessionId: String
    ): Pair<ByteArray, ByteArray> {
        val cleanPin = normalizePin(pin).toByteArray(Charsets.UTF_8)
        val ikm = ByteArray(sharedSecret.size + cleanPin.size)
        System.arraycopy(sharedSecret, 0, ikm, 0, sharedSecret.size)
        System.arraycopy(cleanPin, 0, ikm, sharedSecret.size, cleanPin.size)
        val info = "ferry-v2-join|$serverCertFp|$sessionId".toByteArray(Charsets.UTF_8)
        val hkdf = HKDFBytesGenerator(SHA256Digest())
        hkdf.init(HKDFParameters(ikm, salt, info))
        val okm = ByteArray(64)
        hkdf.generateBytes(okm, 0, 64)
        return okm.copyOfRange(0, 32) to okm.copyOfRange(32, 64)
    }

    fun macJoin(macKey: ByteArray, label: String): String =
        hmacSha256Hex(macKey, label.toByteArray(Charsets.UTF_8))

    fun joinSafetyCode(clientPubHex: String, fleetId: String): String {
        val digest = sha256("ferry-v2-join-code|$clientPubHex|$fleetId".toByteArray(Charsets.UTF_8))
        val value = ((digest[0].toLong() and 0xFF) shl 24) or
            ((digest[1].toLong() and 0xFF) shl 16) or
            ((digest[2].toLong() and 0xFF) shl 8) or
            (digest[3].toLong() and 0xFF)
        return String.format("%04d", value % 10_000L)
    }

    fun deriveFleetApproveKey(
        sharedSecret: ByteArray,
        salt: ByteArray,
        serverCertFp: String,
        requestId: String
    ): ByteArray {
        val info = "ferry-v2-fleet-approve|$serverCertFp|$requestId".toByteArray(Charsets.UTF_8)
        val hkdf = HKDFBytesGenerator(SHA256Digest())
        hkdf.init(HKDFParameters(sharedSecret, salt, info))
        val okm = ByteArray(32)
        hkdf.generateBytes(okm, 0, 32)
        return okm
    }

    fun encryptFleetBundle(
        aeadKey: ByteArray,
        plaintext: ByteArray,
        serverCertFp: String,
        requestId: String
    ): Pair<String, String> {
        val nonce = randomBytes(12)
        val aad = "ferry-v2-fleet-bundle|$serverCertFp|$requestId".toByteArray(Charsets.UTF_8)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aeadKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        val combined = cipher.doFinal(plaintext)
        return toHex(nonce) to toHex(combined)
    }

    fun decryptFleetBundle(
        aeadKey: ByteArray,
        nonceHex: String,
        ciphertextHex: String,
        serverCertFp: String,
        requestId: String
    ): ByteArray {
        val nonce = fromHex(nonceHex) ?: throw FerryCryptoException("Corrupted fleet bundle")
        val combined = fromHex(ciphertextHex) ?: throw FerryCryptoException("Corrupted fleet bundle")
        if (nonce.size != 12 || combined.size <= 16) {
            throw FerryCryptoException("Corrupted fleet bundle")
        }
        val aad = "ferry-v2-fleet-bundle|$serverCertFp|$requestId".toByteArray(Charsets.UTF_8)
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(aeadKey, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            cipher.doFinal(combined)
        } catch (_: Exception) {
            throw FerryCryptoException("Could not decrypt fleet bundle")
        }
    }

    fun encryptFleetKey(
        aeadKey: ByteArray,
        fleetKey: FleetKey,
        serverCertFp: String,
        sessionId: String
    ): Pair<String, String> {
        val nonce = randomBytes(12)
        val aad = "ferry-v2-fleet|$serverCertFp|$sessionId".toByteArray(Charsets.UTF_8)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aeadKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        val combined = cipher.doFinal(fleetKey.rawBytes)
        return toHex(nonce) to toHex(combined)
    }

    fun decryptFleetKey(
        aeadKey: ByteArray,
        nonceHex: String,
        ciphertextHex: String,
        serverCertFp: String,
        sessionId: String
    ): FleetKey {
        val nonce = fromHex(nonceHex) ?: throw FerryCryptoException("Wrong PIN or corrupted payload")
        val combined = fromHex(ciphertextHex) ?: throw FerryCryptoException("Wrong PIN or corrupted payload")
        if (nonce.size != 12 || combined.size <= 16) {
            throw FerryCryptoException("Wrong PIN or corrupted payload")
        }
        val aad = "ferry-v2-fleet|$serverCertFp|$sessionId".toByteArray(Charsets.UTF_8)
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(aeadKey, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            val pt = cipher.doFinal(combined)
            FleetKey.fromRaw(pt)
        } catch (_: Exception) {
            throw FerryCryptoException("Wrong PIN or corrupted key payload")
        }
    }

    fun toHex(bytes: ByteArray): String {
        val hexChars = "0123456789abcdef"
        val out = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            out[i * 2] = hexChars[v ushr 4]
            out[i * 2 + 1] = hexChars[v and 0x0F]
        }
        return String(out)
    }

    fun fromHex(hex: String): ByteArray? {
        val clean = hex.trim()
        if (clean.length % 2 != 0) return null
        val out = ByteArray(clean.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(clean[i * 2], 16)
            val lo = Character.digit(clean[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun base64UrlNoPadEncode(bytes: ByteArray): String =
        Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

    fun base64UrlNoPadDecode(s: String): ByteArray? = try {
        Base64.getUrlDecoder().decode(s)
    } catch (_: Exception) {
        null
    }
}
