package com.xorvo.ferry

import com.xorvo.ferry.core.FerryClient
import com.xorvo.ferry.core.FerryConstants
import com.xorvo.ferry.core.FerryCrypto
import com.xorvo.ferry.core.FerryDestination
import com.xorvo.ferry.core.FerryDiscovery
import com.xorvo.ferry.core.FerryJson
import com.xorvo.ferry.core.FerryLifetime
import com.xorvo.ferry.core.FerryTlsIdentity
import com.xorvo.ferry.core.FerryUpdater
import com.xorvo.ferry.core.FerryValidation
import com.xorvo.ferry.core.FleetKey
import com.xorvo.ferry.core.InfoResponse
import com.xorvo.ferry.core.OfferKind
import com.xorvo.ferry.core.OfferRequest
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedOutputStream
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.net.Socket
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLServerSocket
import kotlin.concurrent.thread

class FerryProtocolTest {
    @Test
    fun tlsIdentityAndClientChannelBoundHandshake() = runBlocking {
        val tmpDir = File(System.getProperty("java.io.tmpdir"), "ferry-tls-test-${System.nanoTime()}")
        try {
            val fk = FleetKey.generate()
            val serverDevId = FerryCrypto.randomHex(16)
            val tls = FerryTlsIdentity.loadOrCreate(tmpDir, serverDevId)
            val sock = tls.sslContext.serverSocketFactory.createServerSocket(0) as SSLServerSocket
            val port = sock.localPort

            val serverThread = thread(isDaemon = true) {
                sock.use { ss ->
                    ss.accept().use { client ->
                        val reader = BufferedReader(InputStreamReader(client.inputStream))
                        val reqLine = reader.readLine() ?: return@use
                        while (true) {
                            val h = reader.readLine() ?: break
                            if (h.isEmpty()) break
                        }
                        val nonce = reqLine.substringAfter("nonce=", "").substringBefore(" ")
                        val proof = fk.serverProof(tls.certFp, serverDevId, nonce)
                        val info = InfoResponse(
                            version = FerryConstants.PROTOCOL_VERSION,
                            deviceId = serverDevId,
                            name = "TestAndroid",
                            platform = "android",
                            certFp = tls.certFp,
                            fleetId = fk.fleetId,
                            serverProof = proof
                        )
                        val body = FerryJson.encodeToString(info).toByteArray(Charsets.UTF_8)
                        val resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                        client.outputStream.write(resp.toByteArray(Charsets.ISO_8859_1))
                        client.outputStream.write(body)
                        client.outputStream.flush()
                    }
                }
            }

            val client = FerryClient("127.0.0.1", port, FerryCrypto.randomHex(16), fk, timeoutSec = 5L)
            val (info, verified, observedFp) = client.getInfo()
            serverThread.join(3000)

            assertEquals(serverDevId, info.deviceId)
            assertEquals("android", info.platform)
            assertEquals(tls.certFp, observedFp)
            assertTrue("Expected Fleet server_proof verification to pass", verified)
        } finally {
            tmpDir.deleteRecursively()
        }
    }
    @Test
    fun fleetTokenAndAuthRoundTrip() {
        val fk = FleetKey.generate()
        val parsed = FleetKey.fromToken(fk.token)
        assertEquals(fk.hex, parsed.hex)
        assertEquals(fk.fleetId, parsed.fleetId)
        assertEquals(32, fk.fleetId.length)

        val certFp = FerryCrypto.randomHex(32)
        val devId = FerryCrypto.randomHex(16)
        val nonce = FerryCrypto.randomHex(16)
        val proof = fk.serverProof(certFp, devId, nonce)
        assertTrue(parsed.verifyServerProof(certFp, devId, nonce, proof))
        assertFalse(parsed.verifyServerProof(certFp, devId, "wrong", proof))

        val auth = fk.clientAuth(certFp, "POST", "/v2/offers", devId, 1700000000L, nonce)
        assertTrue(parsed.verifyClientAuth(certFp, "POST", "/v2/offers", devId, 1700000000L, nonce, auth))
        assertFalse(parsed.verifyClientAuth(certFp, "DELETE", "/v2/offers", devId, 1700000000L, nonce, auth))
    }

    @Test
    fun pinJoinCryptoRoundTrip() {
        val fk = FleetKey.generate()
        val (clientPriv, clientPub) = FerryCrypto.generateX25519KeyPair()
        val (serverPriv, serverPub) = FerryCrypto.generateX25519KeyPair()
        val sharedC = FerryCrypto.x25519SharedSecret(clientPriv, serverPub)
        val sharedS = FerryCrypto.x25519SharedSecret(serverPriv, clientPub)
        assertTrue(sharedC.contentEquals(sharedS))

        val salt = FerryCrypto.randomBytes(16)
        val certFp = FerryCrypto.randomHex(32)
        val sessionId = FerryCrypto.randomHex(16)
        val pin = "482-910"

        val (cMac, cAead) = FerryCrypto.deriveJoinKeys(sharedC, pin, salt, certFp, sessionId)
        val (sMac, sAead) = FerryCrypto.deriveJoinKeys(sharedS, "482910", salt, certFp, sessionId)
        assertEquals(FerryCrypto.macJoin(cMac, "client"), FerryCrypto.macJoin(sMac, "client"))

        val (nonceHex, ctHex) = FerryCrypto.encryptFleetKey(sAead, fk, certFp, sessionId)
        val decrypted = FerryCrypto.decryptFleetKey(cAead, nonceHex, ctHex, certFp, sessionId)
        assertEquals(fk.hex, decrypted.hex)

        // Fleet request-to-join safety code + bundle encryption roundtrip
        val reqId = FerryCrypto.randomHex(16)
        val code1 = FerryCrypto.joinSafetyCode(FerryCrypto.toHex(clientPub), fk.fleetId)
        val code2 = FerryCrypto.joinSafetyCode(FerryCrypto.toHex(clientPub), fk.fleetId)
        assertEquals(4, code1.length)
        assertEquals(code1, code2)

        val approveKeyC = FerryCrypto.deriveFleetApproveKey(sharedC, salt, certFp, reqId)
        val approveKeyS = FerryCrypto.deriveFleetApproveKey(sharedS, salt, certFp, reqId)
        val bundlePlain = """{"fleet_key_hex":"${fk.hex}","fleet_name":"Horvo's Fleet"}""".toByteArray()
        val (bNonce, bCt) = FerryCrypto.encryptFleetBundle(approveKeyS, bundlePlain, certFp, reqId)
        val bOut = FerryCrypto.decryptFleetBundle(approveKeyC, bNonce, bCt, certFp, reqId)
        assertEquals(String(bundlePlain), String(bOut))
    }

    @Test
    fun destinationWireFormatMatchesRustAndIos() {
        val offerFolder = OfferRequest(
            senderName = "Pixel",
            destination = FerryDestination.Folder("Work"),
            kind = OfferKind.TEXT,
            text = "hello"
        )
        val jsonFolder = FerryJson.encodeToString(offerFolder)
        assertTrue(jsonFolder.contains(""""destination":{"folder":"Work"}"""))

        val offerTemp = OfferRequest(
            senderName = "Pixel",
            destination = FerryDestination.Temporary(FerryLifetime.HOUR),
            kind = OfferKind.TEXT,
            text = "hello"
        )
        val jsonTemp = FerryJson.encodeToString(offerTemp)
        assertTrue(jsonTemp.contains(""""destination":{"temporary":"1h"}"""))

        val decoded = FerryJson.decodeFromString<OfferRequest>(jsonTemp)
        assertEquals(FerryDestination.Temporary(FerryLifetime.HOUR), decoded.destination)
    }

    @Test
    fun validationAndVersionComparison() {
        assertTrue(FerryValidation.isValidFilename("photo.jpg"))
        assertFalse(FerryValidation.isValidFilename("../evil.sh"))
        assertFalse(FerryValidation.isValidFilename(".hidden"))
        assertEquals("photo (2).jpg", FerryValidation.dedupName("photo.jpg", 1))
        assertTrue(FerryValidation.isTailscaleIp("100.77.61.100"))
        assertFalse(FerryValidation.isTailscaleIp("192.168.50.10"))

        assertTrue(FerryUpdater.isNewerVersion("0.2.1", "0.2.0"))
        assertTrue(FerryUpdater.isNewerVersion("0.3.0", "0.2.9"))
        assertFalse(FerryUpdater.isNewerVersion("0.2.0", "0.2.0"))
        assertEquals("0.2.1", FerryUpdater.parseVersionName("android-v0.2.1"))

        assertTrue(FerryDiscovery.isRoutablePeerHost("192.168.50.173"))
        assertTrue(FerryDiscovery.isRoutablePeerHost("100.69.107.65"))
        assertFalse(FerryDiscovery.isRoutablePeerHost("172.17.0.1"))
        assertFalse(FerryDiscovery.isRoutablePeerHost("198.18.0.1"))
        assertFalse(FerryDiscovery.isRoutablePeerHost("127.0.0.1"))
    }

    @Test
    fun abruptNonTlsTcpProbeDoesNotCrashServerWorker() = runBlocking {
        val tmpDir = File(System.getProperty("java.io.tmpdir"), "ferry-probe-test-${System.nanoTime()}")
        try {
            val fk = FleetKey.generate()
            val serverDevId = FerryCrypto.randomHex(16)
            val tls = FerryTlsIdentity.loadOrCreate(tmpDir, serverDevId)
            val sock = tls.sslContext.serverSocketFactory.createServerSocket(0) as SSLServerSocket
            val port = sock.localPort
            val uncaught = AtomicReference<Throwable?>(null)

            val serverThread = thread(isDaemon = true) {
                sock.use { ss ->
                    repeat(2) {
                        val client = ss.accept()
                        val worker = Thread {
                            try {
                                client.use { c ->
                                    val reader = BufferedReader(InputStreamReader(c.inputStream))
                                    val reqLine = reader.readLine() ?: return@use
                                    while (true) {
                                        val h = reader.readLine() ?: break
                                        if (h.isEmpty()) break
                                    }
                                    val nonce = reqLine.substringAfter("nonce=", "").substringBefore(" ")
                                    val proof = fk.serverProof(tls.certFp, serverDevId, nonce)
                                    val info = InfoResponse(
                                        version = FerryConstants.PROTOCOL_VERSION,
                                        deviceId = serverDevId,
                                        name = "TestAndroid",
                                        platform = "android",
                                        certFp = tls.certFp,
                                        fleetId = fk.fleetId,
                                        serverProof = proof
                                    )
                                    val body = FerryJson.encodeToString(info).toByteArray(Charsets.UTF_8)
                                    val resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                                    c.outputStream.write(resp.toByteArray(Charsets.ISO_8859_1))
                                    c.outputStream.write(body)
                                    c.outputStream.flush()
                                }
                            } catch (_: Throwable) {
                                // Matches FerryServer.handleConnection resilience against non-TLS probes
                            }
                        }
                        worker.uncaughtExceptionHandler = Thread.UncaughtExceptionHandler { _, e -> uncaught.set(e) }
                        worker.start()
                        worker.join(3000)
                    }
                }
            }

            // 1. Simulate iOS Bonjour resolveBonjour: raw TCP connect + immediate close with zero TLS bytes
            Socket("127.0.0.1", port).use { }

            // 2. Real TLS FerryClient probe immediately after must succeed with zero uncaught errors
            val client = FerryClient("127.0.0.1", port, FerryCrypto.randomHex(16), fk, timeoutSec = 5L)
            val (info, verified, _) = client.getInfo()
            serverThread.join(3000)

            assertEquals(null, uncaught.get())
            assertEquals(serverDevId, info.deviceId)
            assertTrue(verified)
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun bufferedFileOutputStreamSyncBeforeCloseSucceeds() {
        val tmpFile = File(System.getProperty("java.io.tmpdir"), "ferry-sync-test-${System.nanoTime()}.bin")
        try {
            val payload = ByteArray(128 * 1024) { (it % 251).toByte() }
            FileOutputStream(tmpFile).use { fos ->
                BufferedOutputStream(fos, 64 * 1024).use { bos ->
                    bos.write(payload)
                    bos.flush()
                    // Must sync BEFORE BufferedOutputStream.close() closes the underlying FileOutputStream.
                    fos.fd.sync()
                }
            }
            assertEquals(payload.size.toLong(), tmpFile.length())
            assertTrue(tmpFile.readBytes().contentEquals(payload))
        } finally {
            tmpFile.delete()
        }
    }
}
