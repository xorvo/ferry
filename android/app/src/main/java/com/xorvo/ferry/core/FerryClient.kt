package com.xorvo.ferry.core

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import okhttp3.Call
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.net.SocketFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

class FerryClientException(
    val code: Kind,
    override val message: String
) : Exception(message) {
    enum class Kind {
        PROTOCOL_MISMATCH,
        FINGERPRINT_MISMATCH,
        PAIRING_REQUIRED,
        DECLINED,
        APPROVAL_TIMED_OUT,
        CANCELLED,
        SERVER_ERROR,
        HASH_MISMATCH,
        NETWORK
    }
}

data class FerryUploadItem(
    val filename: String,
    val size: Long,
    val openStream: () -> InputStream
)

data class TextSendResult(
    val clipboard: Boolean,
    val savedAs: String?,
    val receivedFleetToken: String?
)

data class FilesSendResult(
    val saved: List<SavedItem>,
    val receivedFleetToken: String?
)

/**
 * Pure-Kotlin HTTPS/TLS 1.3 Ferry v0.2 client with certificate-fingerprint channel binding,
 * constant-memory streaming uploads (64 KiB buffer), rolling wire speed, and cancellation.
 */
class FerryClient(
    private val host: String,
    private val port: Int,
    private val deviceId: String,
    private val fleetKey: FleetKey?,
    timeoutSec: Long = 15L,
    socketFactory: SocketFactory? = null
) {
    private val capturedCertFp = AtomicReference<String?>(null)
    private val cancelled = AtomicBoolean(false)
    private val activeCall = AtomicReference<Call?>(null)
    private val http: OkHttpClient

    init {
        val trustManager = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull() ?: return
                capturedCertFp.set(FerryCrypto.sha256Hex(leaf.encoded))
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val sslContext = SSLContext.getInstance("TLS")
        sslContext.init(null, arrayOf(trustManager), SecureRandom())

        val builder = OkHttpClient.Builder()
            .sslSocketFactory(sslContext.socketFactory, trustManager)
            .hostnameVerifier { _, session ->
                // Always capture actual leaf certificate from the active TLS session (even on resumed sessions)
                val leaf = runCatching { session.peerCertificates.firstOrNull() as? X509Certificate }.getOrNull()
                if (leaf != null) {
                    capturedCertFp.set(FerryCrypto.sha256Hex(leaf.encoded))
                }
                true
            }
            .connectTimeout(timeoutSec.coerceAtMost(10L), TimeUnit.SECONDS)
            .readTimeout(timeoutSec, TimeUnit.SECONDS)
            .writeTimeout(600L, TimeUnit.SECONDS)
            .callTimeout(0L, TimeUnit.SECONDS)
        if (socketFactory != null) {
            builder.socketFactory(socketFactory)
        }
        http = builder.build()
    }

    fun cancel() {
        cancelled.set(true)
        activeCall.getAndSet(null)?.cancel()
    }

    private fun baseUrl(): String {
        val h = if (host.contains(':') && !host.startsWith("[")) "[$host]" else host
        return "https://$h:$port"
    }

    private fun checkCancelled() {
        if (cancelled.get()) throw FerryClientException(FerryClientException.Kind.CANCELLED, "Transfer cancelled")
    }

    private fun applyAuth(
        builder: Request.Builder,
        method: String,
        path: String,
        serverCertFp: String,
        uploadToken: String? = null
    ) {
        builder.header("X-Ferry-Device-Id", deviceId)
        if (uploadToken != null) {
            builder.header("X-Ferry-Upload-Token", uploadToken)
        }
        val fk = fleetKey ?: return
        val ts = System.currentTimeMillis() / 1000L
        val nonce = FerryCrypto.randomHex(16)
        val auth = fk.clientAuth(serverCertFp, method, path, deviceId, ts, nonce)
        builder.header("X-Ferry-Timestamp", ts.toString())
        builder.header("X-Ferry-Nonce", nonce)
        builder.header("X-Ferry-Auth", auth)
    }

    private inline fun <reified T> executeJson(req: Request): T {
        checkCancelled()
        val call = http.newCall(req)
        activeCall.set(call)
        try {
            call.execute().use { resp ->
                val body = resp.body?.string().orEmpty()
                if (!resp.isSuccessful) {
                    val errMsg = runCatching {
                        FerryJson.decodeFromString<ErrorResponse>(body).error
                    }.getOrNull()?.takeIf { it.isNotBlank() } ?: "HTTP ${resp.code}"
                    if (resp.code == 403) {
                        throw FerryClientException(FerryClientException.Kind.PAIRING_REQUIRED, errMsg)
                    }
                    throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, errMsg)
                }
                return FerryJson.decodeFromString(body)
            }
        } catch (e: FerryClientException) {
            throw e
        } catch (e: CancellationException) {
            throw FerryClientException(FerryClientException.Kind.CANCELLED, "Transfer cancelled")
        } catch (e: Exception) {
            if (cancelled.get()) {
                throw FerryClientException(FerryClientException.Kind.CANCELLED, "Transfer cancelled")
            }
            throw FerryClientException(FerryClientException.Kind.NETWORK, e.message ?: "Network error")
        } finally {
            activeCall.compareAndSet(call, null)
        }
    }

    suspend fun getInfo(): Triple<InfoResponse, Boolean, String> = withContext(Dispatchers.IO) {
        val nonce = FerryCrypto.randomHex(16)
        val req = Request.Builder()
            .url("${baseUrl()}/v2/info?nonce=$nonce")
            .get()
            .build()
        val info: InfoResponse = executeJson(req)
        if (info.version != FerryConstants.PROTOCOL_VERSION) {
            throw FerryClientException(
                FerryClientException.Kind.PROTOCOL_MISMATCH,
                "Incompatible Ferry protocol version ${info.version}"
            )
        }
        val observedFp = capturedCertFp.get()
            ?: throw FerryClientException(FerryClientException.Kind.FINGERPRINT_MISMATCH, "Missing server certificate")
        if (!FerryCrypto.constantTimeEqualHex(observedFp, info.certFp)) {
            throw FerryClientException(FerryClientException.Kind.FINGERPRINT_MISMATCH, "Device TLS certificate mismatch")
        }
        val verified = fleetKey != null &&
            info.serverProof != null &&
            fleetKey.verifyServerProof(observedFp, info.deviceId, nonce, info.serverProof)
        Triple(info, verified, observedFp)
    }

    private suspend fun ensureCertFp(): String {
        capturedCertFp.get()?.let { return it }
        return getInfo().third
    }

    private suspend fun waitForApproval(
        transferId: String,
        statusToken: String?,
        pollAfterMs: Long,
        serverCertFp: String
    ): TransferStatusResponse {
        val intervalMs = pollAfterMs.coerceIn(300L, 2000L)
        val deadline = System.currentTimeMillis() + 125_000L
        val statusPath = "/v2/transfers/$transferId/status"
        while (true) {
            checkCancelled()
            delay(intervalMs)
            checkCancelled()
            val status = withContext(Dispatchers.IO) {
                val b = Request.Builder().url("${baseUrl()}$statusPath").get()
                applyAuth(b, "GET", statusPath, serverCertFp, uploadToken = statusToken)
                executeJson<TransferStatusResponse>(b.build())
            }
            when (status.status) {
                "pending" -> {
                    if (System.currentTimeMillis() >= deadline) {
                        throw FerryClientException(
                            FerryClientException.Kind.APPROVAL_TIMED_OUT,
                            "Timed out waiting for the receiver to accept"
                        )
                    }
                }
                "accepted", "completed" -> return status
                "rejected" -> throw FerryClientException(
                    FerryClientException.Kind.DECLINED,
                    "Transfer was declined by the receiver"
                )
                else -> throw FerryClientException(
                    FerryClientException.Kind.SERVER_ERROR,
                    "Unexpected status: ${status.status}"
                )
            }
        }
    }

    suspend fun sendText(
        senderName: String,
        text: String,
        destination: FerryDestination = FerryDestination.Inbox,
        save: Boolean = false,
        onWaitingForApproval: (() -> Unit)? = null
    ): TextSendResult = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val offer = OfferRequest(
            senderName = senderName,
            destination = destination,
            kind = OfferKind.TEXT,
            text = text,
            save = save
        )
        val reqBody = FerryJson.encodeToString(offer).toRequestBody(JSON_MEDIA)
        val offerReq = Request.Builder()
            .url("${baseUrl()}/v2/offers")
            .post(reqBody)
            .apply { applyAuth(this, "POST", "/v2/offers", fp) }
            .build()
        val resp: OfferResponse = executeJson(offerReq)
        if (resp.status == "completed") {
            return@withContext TextSendResult(
                clipboard = resp.clipboard ?: false,
                savedAs = resp.savedAs,
                receivedFleetToken = null
            )
        }
        if (resp.status == "pending" && resp.transferId != null) {
            onWaitingForApproval?.invoke()
            val approved = waitForApproval(
                transferId = resp.transferId,
                statusToken = resp.statusToken,
                pollAfterMs = resp.pollAfterMs ?: 500L,
                serverCertFp = fp
            )
            return@withContext TextSendResult(
                clipboard = approved.clipboard ?: false,
                savedAs = approved.savedAs,
                receivedFleetToken = approved.fleetToken
            )
        }
        throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Transfer was not accepted")
    }

    suspend fun sendFiles(
        senderName: String,
        files: List<FerryUploadItem>,
        destination: FerryDestination = FerryDestination.Inbox,
        onWaitingForApproval: (() -> Unit)? = null,
        onProgress: ((TransferProgress) -> Unit)? = null
    ): FilesSendResult = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val totalBytes = files.sumOf { it.size }
        val offer = OfferRequest(
            senderName = senderName,
            destination = destination,
            kind = OfferKind.FILES,
            items = files.map { OfferItem(path = it.filename, size = it.size) }
        )
        val offerReq = Request.Builder()
            .url("${baseUrl()}/v2/offers")
            .post(FerryJson.encodeToString(offer).toRequestBody(JSON_MEDIA))
            .apply { applyAuth(this, "POST", "/v2/offers", fp) }
            .build()
        val accepted: OfferResponse = executeJson(offerReq)

        val transferId: String
        val uploadToken: String
        var receivedFleetToken: String? = null

        if (accepted.status == "accepted" && accepted.transferId != null && accepted.uploadToken != null) {
            transferId = accepted.transferId
            uploadToken = accepted.uploadToken
        } else if (accepted.status == "pending" && accepted.transferId != null) {
            onWaitingForApproval?.invoke()
            val approved = waitForApproval(
                transferId = accepted.transferId,
                statusToken = accepted.statusToken,
                pollAfterMs = accepted.pollAfterMs ?: 500L,
                serverCertFp = fp
            )
            transferId = accepted.transferId
            uploadToken = approved.uploadToken
                ?: throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Missing upload token")
            receivedFleetToken = approved.fleetToken
        } else {
            throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Transfer was not accepted")
        }

        val committedItems = mutableListOf<CommitItem>()
        var completedBytes = 0L
        var totalWireSec = 0.0

        try {
            for ((idx, item) in files.withIndex()) {
                checkCancelled()
                onProgress?.invoke(
                    TransferProgress(
                        currentFile = "Preparing ${item.filename}…",
                        bytesSent = completedBytes,
                        totalBytes = totalBytes,
                        bytesPerSecond = 0.0,
                        itemIndex = idx,
                        totalItems = files.size
                    )
                )
                val (localSha, verifiedSize) = item.openStream().use { FerryCrypto.sha256Stream(it) }
                checkCancelled()

                val itemPath = "/v2/transfers/$transferId/items/$idx"
                val itemStartMs = System.currentTimeMillis()
                val baseCompleted = completedBytes

                val streamBody = object : RequestBody() {
                    override fun contentType() = OCTET_MEDIA
                    override fun contentLength() = verifiedSize
                    override fun isOneShot() = true
                    override fun writeTo(sink: BufferedSink) {
                        val buf = ByteArray(64 * 1024)
                        var sent = 0L
                        var lastEmitMs = 0L
                        var windowStartMs = System.currentTimeMillis()
                        var windowBytes = 0L
                        var smoothedBps = 0.0

                        item.openStream().use { inp ->
                            while (true) {
                                if (cancelled.get()) {
                                    throw java.io.IOException("Cancelled")
                                }
                                val n = inp.read(buf)
                                if (n <= 0) break
                                sink.write(buf, 0, n)
                                sent += n
                                val now = System.currentTimeMillis()
                                if (now - lastEmitMs >= 100L || sent >= verifiedSize) {
                                    lastEmitMs = now
                                    val dtSec = (now - windowStartMs) / 1000.0
                                    if (dtSec >= 0.35) {
                                        val inst = (sent - windowBytes) / dtSec
                                        smoothedBps = if (smoothedBps == 0.0) inst else smoothedBps * 0.3 + inst * 0.7
                                        windowStartMs = now
                                        windowBytes = sent
                                    }
                                    val bps = if (smoothedBps > 0.0) {
                                        smoothedBps
                                    } else {
                                        val elapsed = ((now - itemStartMs) / 1000.0).coerceAtLeast(0.05)
                                        sent / elapsed
                                    }
                                    onProgress?.invoke(
                                        TransferProgress(
                                            currentFile = item.filename,
                                            bytesSent = baseCompleted + sent,
                                            totalBytes = totalBytes,
                                            bytesPerSecond = bps,
                                            itemIndex = idx,
                                            totalItems = files.size
                                        )
                                    )
                                }
                            }
                        }
                    }
                }

                val putReq = Request.Builder()
                    .url("${baseUrl()}$itemPath")
                    .put(streamBody)
                    .apply { applyAuth(this, "PUT", itemPath, fp, uploadToken = uploadToken) }
                    .build()

                val receipt: ItemUploadResponse = executeJson(putReq)
                totalWireSec += ((System.currentTimeMillis() - itemStartMs) / 1000.0).coerceAtLeast(0.001)
                if (receipt.index != idx || receipt.size != verifiedSize || receipt.sha256 != localSha) {
                    throw FerryClientException(
                        FerryClientException.Kind.HASH_MISMATCH,
                        "Verification failed for ${item.filename}"
                    )
                }
                completedBytes += verifiedSize
                onProgress?.invoke(
                    TransferProgress(
                        currentFile = item.filename,
                        bytesSent = completedBytes,
                        totalBytes = totalBytes,
                        bytesPerSecond = completedBytes / totalWireSec.coerceAtLeast(0.05),
                        itemIndex = idx + 1,
                        totalItems = files.size
                    )
                )
                committedItems.add(CommitItem(index = idx, sha256 = localSha))
            }
        } catch (e: Exception) {
            sendCancelCleanup(transferId, uploadToken, fp)
            throw e
        }

        val commitPath = "/v2/transfers/$transferId/commit"
        val commitReq = Request.Builder()
            .url("${baseUrl()}$commitPath")
            .post(FerryJson.encodeToString(CommitRequest(committedItems)).toRequestBody(JSON_MEDIA))
            .apply { applyAuth(this, "POST", commitPath, fp, uploadToken = uploadToken) }
            .build()
        val commitResp: CommitResponse = executeJson(commitReq)
        FilesSendResult(saved = commitResp.saved, receivedFleetToken = receivedFleetToken)
    }

    private fun sendCancelCleanup(transferId: String, uploadToken: String, serverCertFp: String) {
        runCatching {
            val path = "/v2/transfers/$transferId"
            val cleanupClient = FerryClient(host, port, deviceId, fleetKey, timeoutSec = 3L)
            val delReq = Request.Builder()
                .url("${cleanupClient.baseUrl()}$path")
                .delete()
                .apply { cleanupClient.applyAuth(this, "DELETE", path, serverCertFp, uploadToken = uploadToken) }
                .build()
            cleanupClient.http.newCall(delReq).execute().close()
        }
    }

    suspend fun joinViaPin(myName: String, pin: String): FleetKey = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val (clientPriv, clientPub) = FerryCrypto.generateX25519KeyPair()

        val startReq = Request.Builder()
            .url("${baseUrl()}/v2/join/start")
            .post(
                FerryJson.encodeToString(
                    JoinStartRequest(
                        deviceId = deviceId,
                        name = myName,
                        clientEphemeralPub = FerryCrypto.toHex(clientPub)
                    )
                ).toRequestBody(JSON_MEDIA)
            )
            .build()
        val startResp: JoinStartResponse = executeJson(startReq)

        val serverPub = FerryCrypto.fromHex(startResp.serverEphemeralPub)
            ?: throw FerryCryptoException("Invalid server ephemeral key")
        val salt = FerryCrypto.fromHex(startResp.salt)
            ?: throw FerryCryptoException("Invalid salt")
        val shared = FerryCrypto.x25519SharedSecret(clientPriv, serverPub)
        val (macKey, aeadKey) = FerryCrypto.deriveJoinKeys(shared, pin, salt, fp, startResp.sessionId)

        val finishReq = Request.Builder()
            .url("${baseUrl()}/v2/join/finish")
            .post(
                FerryJson.encodeToString(
                    JoinFinishRequest(
                        sessionId = startResp.sessionId,
                        clientMac = FerryCrypto.macJoin(macKey, "client")
                    )
                ).toRequestBody(JSON_MEDIA)
            )
            .build()
        val finishResp: JoinFinishResponse = executeJson(finishReq)

        val expectedServerMac = FerryCrypto.macJoin(macKey, "server")
        if (!FerryCrypto.constantTimeEqualHex(expectedServerMac, finishResp.serverMac)) {
            throw FerryCryptoException("Wrong PIN or corrupted key payload")
        }
        val fleetKey = FerryCrypto.decryptFleetKey(
            aeadKey = aeadKey,
            nonceHex = finishResp.nonce,
            ciphertextHex = finishResp.ciphertext,
            serverCertFp = fp,
            sessionId = startResp.sessionId
        )
        if (fleetKey.fleetId != finishResp.fleetId) {
            throw FerryCryptoException("Fleet ID mismatch")
        }
        fleetKey
    }

    suspend fun getFleetPeers(): FleetPeersResponse = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val req = Request.Builder()
            .url("${baseUrl()}/v2/fleet/peers")
            .get()
            .apply { applyAuth(this, "GET", "/v2/fleet/peers", fp) }
            .build()
        executeJson(req)
    }

    suspend fun syncFleetPeers(peers: List<FleetPeerInfo>): FleetPeersResponse = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val body = FerryJson.encodeToString(FleetPeersSyncRequest(peers = peers)).toRequestBody(JSON_MEDIA)
        val req = Request.Builder()
            .url("${baseUrl()}/v2/fleet/peers")
            .post(body)
            .apply { applyAuth(this, "POST", "/v2/fleet/peers", fp) }
            .build()
        try {
            executeJson(req)
        } catch (e: FerryClientException) {
            if (e.code == FerryClientException.Kind.NETWORK) throw e
            // Fall back to GET /v2/fleet/peers for older peers that predate bidirectional sync
            getFleetPeers()
        }
    }

    // MARK: - Fleet Hub Buffer Client (/v2/hub/...)

    suspend fun sendTextViaHub(
        targetDeviceId: String,
        targetName: String,
        senderName: String,
        text: String,
        destination: FerryDestination = FerryDestination.Inbox,
        save: Boolean = false
    ): HubOfferResponse = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val offer = HubOfferRequest(
            targetDeviceId = targetDeviceId,
            targetName = targetName,
            senderName = senderName,
            destination = destination,
            kind = OfferKind.TEXT,
            text = text,
            save = save
        )
        val req = Request.Builder()
            .url("${baseUrl()}/v2/hub/offers")
            .post(FerryJson.encodeToString(offer).toRequestBody(JSON_MEDIA))
            .apply { applyAuth(this, "POST", "/v2/hub/offers", fp) }
            .build()
        executeJson(req)
    }

    suspend fun sendFilesViaHub(
        targetDeviceId: String,
        targetName: String,
        senderName: String,
        files: List<FerryUploadItem>,
        destination: FerryDestination = FerryDestination.Inbox,
        onProgress: ((TransferProgress) -> Unit)? = null
    ): HubCommitResponse = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val totalBytes = files.sumOf { it.size }
        val offer = HubOfferRequest(
            targetDeviceId = targetDeviceId,
            targetName = targetName,
            senderName = senderName,
            destination = destination,
            kind = OfferKind.FILES,
            items = files.map { OfferItem(path = it.filename, size = it.size) }
        )
        val offerReq = Request.Builder()
            .url("${baseUrl()}/v2/hub/offers")
            .post(FerryJson.encodeToString(offer).toRequestBody(JSON_MEDIA))
            .apply { applyAuth(this, "POST", "/v2/hub/offers", fp) }
            .build()
        val accepted: HubOfferResponse = executeJson(offerReq)
        val bundleId = accepted.bundleId
        val uploadToken = accepted.uploadToken
            ?: throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Hub did not accept buffered upload")

        val committedItems = mutableListOf<CommitItem>()
        var completedBytes = 0L
        var totalWireSec = 0.0

        try {
            for ((idx, item) in files.withIndex()) {
                checkCancelled()
                onProgress?.invoke(
                    TransferProgress(
                        currentFile = "Preparing ${item.filename}…",
                        bytesSent = completedBytes,
                        totalBytes = totalBytes,
                        bytesPerSecond = 0.0,
                        itemIndex = idx,
                        totalItems = files.size
                    )
                )
                val (localSha, verifiedSize) = item.openStream().use { FerryCrypto.sha256Stream(it) }
                checkCancelled()

                val itemPath = "/v2/hub/bundles/$bundleId/items/$idx"
                val itemStartMs = System.currentTimeMillis()
                val baseCompleted = completedBytes

                val streamBody = object : RequestBody() {
                    override fun contentType() = OCTET_MEDIA
                    override fun contentLength() = verifiedSize
                    override fun isOneShot() = true
                    override fun writeTo(sink: BufferedSink) {
                        val buf = ByteArray(64 * 1024)
                        var sent = 0L
                        var lastEmitMs = 0L
                        var windowStartMs = System.currentTimeMillis()
                        var windowBytes = 0L
                        var smoothedBps = 0.0

                        item.openStream().use { inp ->
                            while (true) {
                                if (cancelled.get()) throw java.io.IOException("Cancelled")
                                val n = inp.read(buf)
                                if (n <= 0) break
                                sink.write(buf, 0, n)
                                sent += n
                                val now = System.currentTimeMillis()
                                if (now - lastEmitMs >= 100L || sent >= verifiedSize) {
                                    lastEmitMs = now
                                    val dtSec = (now - windowStartMs) / 1000.0
                                    if (dtSec >= 0.35) {
                                        val inst = (sent - windowBytes) / dtSec
                                        smoothedBps = if (smoothedBps == 0.0) inst else smoothedBps * 0.3 + inst * 0.7
                                        windowStartMs = now
                                        windowBytes = sent
                                    }
                                    val bps = if (smoothedBps > 0.0) {
                                        smoothedBps
                                    } else {
                                        sent / ((now - itemStartMs) / 1000.0).coerceAtLeast(0.05)
                                    }
                                    onProgress?.invoke(
                                        TransferProgress(
                                            currentFile = item.filename,
                                            bytesSent = baseCompleted + sent,
                                            totalBytes = totalBytes,
                                            bytesPerSecond = bps,
                                            itemIndex = idx,
                                            totalItems = files.size
                                        )
                                    )
                                }
                            }
                        }
                    }
                }

                val putReq = Request.Builder()
                    .url("${baseUrl()}$itemPath")
                    .put(streamBody)
                    .apply { applyAuth(this, "PUT", itemPath, fp, uploadToken = uploadToken) }
                    .build()

                val receipt: ItemUploadResponse = executeJson(putReq)
                totalWireSec += ((System.currentTimeMillis() - itemStartMs) / 1000.0).coerceAtLeast(0.001)
                if (receipt.index != idx || receipt.size != verifiedSize || receipt.sha256 != localSha) {
                    throw FerryClientException(
                        FerryClientException.Kind.HASH_MISMATCH,
                        "Verification failed for ${item.filename}"
                    )
                }
                completedBytes += verifiedSize
                onProgress?.invoke(
                    TransferProgress(
                        currentFile = item.filename,
                        bytesSent = completedBytes,
                        totalBytes = totalBytes,
                        bytesPerSecond = completedBytes / totalWireSec.coerceAtLeast(0.05),
                        itemIndex = idx + 1,
                        totalItems = files.size
                    )
                )
                committedItems.add(CommitItem(index = idx, sha256 = localSha))
            }
        } catch (e: Exception) {
            sendHubCancelCleanup(bundleId, uploadToken, fp)
            throw e
        }

        val commitPath = "/v2/hub/bundles/$bundleId/commit"
        val commitReq = Request.Builder()
            .url("${baseUrl()}$commitPath")
            .post(FerryJson.encodeToString(CommitRequest(committedItems)).toRequestBody(JSON_MEDIA))
            .apply { applyAuth(this, "POST", commitPath, fp, uploadToken = uploadToken) }
            .build()
        executeJson(commitReq)
    }

    private fun sendHubCancelCleanup(bundleId: String, uploadToken: String, serverCertFp: String) {
        runCatching {
            val path = "/v2/hub/bundles/$bundleId"
            val cleanupClient = FerryClient(host, port, deviceId, fleetKey, timeoutSec = 3L)
            val delReq = Request.Builder()
                .url("${cleanupClient.baseUrl()}$path")
                .delete()
                .apply { cleanupClient.applyAuth(this, "DELETE", path, serverCertFp, uploadToken = uploadToken) }
                .build()
            cleanupClient.http.newCall(delReq).execute().close()
        }
    }

    suspend fun getHubPending(): HubPendingResponse = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val req = Request.Builder()
            .url("${baseUrl()}/v2/hub/pending")
            .get()
            .apply { applyAuth(this, "GET", "/v2/hub/pending", fp) }
            .build()
        executeJson(req)
    }

    suspend fun downloadHubItemToFile(
        bundleId: String,
        index: Int,
        expectedSha256: String,
        destFile: File
    ): Long = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val path = "/v2/hub/bundles/$bundleId/items/$index"
        val req = Request.Builder()
            .url("${baseUrl()}$path")
            .get()
            .apply { applyAuth(this, "GET", path, fp) }
            .build()
        val call = http.newCall(req)
        activeCall.set(call)
        try {
            call.execute().use { resp ->
                if (!resp.isSuccessful) {
                    throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Hub download HTTP ${resp.code}")
                }
                val body = resp.body
                    ?: throw FerryClientException(FerryClientException.Kind.NETWORK, "Empty hub download body")
                val md = MessageDigest.getInstance("SHA-256")
                val buf = ByteArray(64 * 1024)
                var total = 0L
                FileOutputStream(destFile).use { fos ->
                    body.byteStream().use { inp ->
                        while (true) {
                            val n = inp.read(buf)
                            if (n <= 0) break
                            md.update(buf, 0, n)
                            fos.write(buf, 0, n)
                            total += n
                        }
                    }
                    fos.fd.sync()
                }
                val actualSha = FerryCrypto.toHex(md.digest())
                if (!FerryCrypto.constantTimeEqualHex(actualSha, expectedSha256)) {
                    destFile.delete()
                    throw FerryClientException(FerryClientException.Kind.HASH_MISMATCH, "Hub item SHA-256 mismatch")
                }
                total
            }
        } finally {
            activeCall.compareAndSet(call, null)
        }
    }

    suspend fun ackHubBundle(bundleId: String) = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val path = "/v2/hub/bundles/$bundleId/ack"
        val req = Request.Builder()
            .url("${baseUrl()}$path")
            .post(ByteArray(0).toRequestBody(null))
            .apply { applyAuth(this, "POST", path, fp) }
            .build()
        val call = http.newCall(req)
        call.execute().use { resp ->
            if (!resp.isSuccessful) {
                throw FerryClientException(FerryClientException.Kind.SERVER_ERROR, "Hub ack HTTP ${resp.code}")
            }
        }
    }

    suspend fun submitFleetJoinRequest(
        requestId: String,
        myName: String,
        clientPubHex: String
    ): Pair<FleetJoinRequestResponse, String> = withContext(Dispatchers.IO) {
        val fp = ensureCertFp()
        val body = FerryJson.encodeToString(
            FleetJoinRequest(
                requestId = requestId,
                deviceId = deviceId,
                name = myName,
                platform = "android",
                clientEphemeralPub = clientPubHex
            )
        ).toRequestBody(JSON_MEDIA)
        val req = Request.Builder()
            .url("${baseUrl()}/v2/fleet/join-request")
            .post(body)
            .build()
        val resp: FleetJoinRequestResponse = executeJson(req)
        resp to fp
    }

    suspend fun pollFleetJoinStatus(requestId: String, statusToken: String): FleetJoinStatusResponse =
        withContext(Dispatchers.IO) {
            val path = "/v2/fleet/join-request/$requestId/status"
            val req = Request.Builder()
                .url("${baseUrl()}$path")
                .get()
                .header("X-Ferry-Device-Id", deviceId)
                .header("X-Ferry-Upload-Token", statusToken)
                .build()
            executeJson(req)
        }

    suspend fun cancelFleetJoin(requestId: String, statusToken: String) = withContext(Dispatchers.IO) {
        runCatching {
            val path = "/v2/fleet/join-request/$requestId"
            val req = Request.Builder()
                .url("${baseUrl()}$path")
                .delete()
                .header("X-Ferry-Device-Id", deviceId)
                .header("X-Ferry-Upload-Token", statusToken)
                .build()
            http.newCall(req).execute().close()
        }
    }

    fun decryptApprovedBundle(
        requestId: String,
        serverCertFp: String,
        clientPriv: X25519PrivateKeyParameters,
        status: FleetJoinStatusResponse
    ): FleetBundle {
        val serverPub = FerryCrypto.fromHex(status.serverEphemeralPub.orEmpty())
            ?: throw FerryCryptoException("Missing server ephemeral key")
        val salt = FerryCrypto.fromHex(status.salt.orEmpty())
            ?: throw FerryCryptoException("Missing salt")
        val shared = FerryCrypto.x25519SharedSecret(clientPriv, serverPub)
        val aeadKey = FerryCrypto.deriveFleetApproveKey(shared, salt, serverCertFp, requestId)
        val pt = FerryCrypto.decryptFleetBundle(
            aeadKey = aeadKey,
            nonceHex = status.nonce.orEmpty(),
            ciphertextHex = status.ciphertext.orEmpty(),
            serverCertFp = serverCertFp,
            requestId = requestId
        )
        return FerryJson.decodeFromString(String(pt, Charsets.UTF_8))
    }

    companion object {
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()
        private val OCTET_MEDIA = "application/octet-stream".toMediaType()

        /**
         * Returns the active Wi-Fi Network's SocketFactory for private LAN IPs so Tailscale
         * Exit Nodes don't intercept local LAN traffic. Returns null for Tailscale/public IPs.
         */
        @Suppress("DEPRECATION")
        fun socketFactoryForHost(context: Context, host: String): SocketFactory? {
            if (!FerryValidation.isPrivateLanIp(host)) return null
            return runCatching {
                val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                cm.allNetworks.firstOrNull { net ->
                    val caps = cm.getNetworkCapabilities(net)
                    caps != null &&
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                        !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                }?.socketFactory
            }.getOrNull()
        }
    }
}
