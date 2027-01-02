package com.xorvo.ferry.core

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.webkit.MimeTypeMap
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.encodeToString
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.SocketException
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Embedded HTTPS/TLS 1.3 Ferry v0.2 receiver server built directly on SSLServerSocket:
 * - Constant-RAM streaming writes (1 MiB buffered disk writes + 1-pass SHA-256 + fsync)
 * - Live IncomingProgress updates for UI and Foreground Service notification
 * - Full Ask / My Devices Only / Open policy support with Accept & Always Trust
 * - 6-digit LAN PIN invite window (X25519 + HKDF + AES-256-GCM)
 */
class FerryServer(
    private val context: Context,
    private val store: FerryStore,
    private val onArrivalNotification: ((ReceivedRecord) -> Unit)? = null,
    private val onPendingOfferNotification: ((PendingIncomingOffer) -> Unit)? = null,
    private val onPendingJoinNotification: ((PendingJoinRequestUi) -> Unit)? = null
) {
    private val _isRunning = MutableStateFlow(false)
    val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

    private val _port = MutableStateFlow(FerryConstants.DEFAULT_PORT)
    val port: StateFlow<Int> = _port.asStateFlow()

    private val _localIps = MutableStateFlow<List<String>>(emptyList())
    val localIps: StateFlow<List<String>> = _localIps.asStateFlow()

    private val _lastError = MutableStateFlow<String?>(null)
    val lastError: StateFlow<String?> = _lastError.asStateFlow()

    private val _activeInvitePin = MutableStateFlow<String?>(null)
    val activeInvitePin: StateFlow<String?> = _activeInvitePin.asStateFlow()

    private val _inviteExpiresAtMs = MutableStateFlow<Long?>(null)
    val inviteExpiresAtMs: StateFlow<Long?> = _inviteExpiresAtMs.asStateFlow()

    private val _pendingOffers = MutableStateFlow<List<PendingIncomingOffer>>(emptyList())
    val pendingOffers: StateFlow<List<PendingIncomingOffer>> = _pendingOffers.asStateFlow()

    private val _pendingJoinRequests = MutableStateFlow<List<PendingJoinRequestUi>>(emptyList())
    val pendingJoinRequests: StateFlow<List<PendingJoinRequestUi>> = _pendingJoinRequests.asStateFlow()

    private val _incomingTransfer = MutableStateFlow<IncomingProgress?>(null)
    val incomingTransfer: StateFlow<IncomingProgress?> = _incomingTransfer.asStateFlow()

    private val _lastArrival = MutableStateFlow<ReceivedRecord?>(null)
    val lastArrival: StateFlow<ReceivedRecord?> = _lastArrival.asStateFlow()

    private val tlsIdentity: FerryTlsIdentity by lazy {
        FerryTlsIdentity.loadOrCreate(context.filesDir, store.deviceId)
    }

    private val executor = Executors.newCachedThreadPool()
    @Volatile
    private var serverSocket: SSLServerSocket? = null
    private var acceptThread: Thread? = null

    private enum class AuthTrust { FLEET, UNAUTHENTICATED }

    private data class StagedSlot(
        val requestedName: String,
        val expectedSize: Long,
        var stagedFile: File? = null,
        var sha256: String? = null
    )

    private data class ActiveTransfer(
        val uploadToken: String,
        val senderName: String,
        val destination: FerryDestination,
        val isFolder: Boolean,
        val rootName: String?,
        val slots: List<StagedSlot>,
        val totalBytes: Long,
        var completedBytes: Long = 0L,
        val createdAtMs: Long = System.currentTimeMillis()
    )

    private sealed class PendingState {
        data object Pending : PendingState()
        data class Accepted(val uploadToken: String, val fleetToken: String?) : PendingState()
        data class Completed(val clipboard: Boolean, val savedAs: String?, val fleetToken: String?) : PendingState()
        data object Rejected : PendingState()
    }

    private data class PendingOfferEntry(
        val statusToken: String,
        val senderDeviceId: String,
        val offer: OfferRequest,
        val summary: String,
        val totalBytes: Long,
        val expiresAtMs: Long,
        var state: PendingState = PendingState.Pending
    )

    private data class JoinSession(
        val shared: ByteArray,
        val salt: ByteArray,
        val createdAtMs: Long = System.currentTimeMillis()
    )

    private class ActiveInvite(
        val pin: String,
        val expiresAtMs: Long,
        var failures: Int = 0,
        val sessions: MutableMap<String, JoinSession> = mutableMapOf()
    )

    private sealed class PendingJoinState {
        data object Pending : PendingJoinState()
        data class Approved(
            val serverEphemeralPub: String,
            val salt: String,
            val nonce: String,
            val ciphertext: String
        ) : PendingJoinState()
        data object Rejected : PendingJoinState()
    }

    private data class PendingJoinEntry(
        val statusToken: String,
        val deviceId: String,
        val name: String,
        val platform: String,
        val clientEphemeralPub: ByteArray,
        val safetyCode: String,
        val expiresAtMs: Long,
        var state: PendingJoinState = PendingJoinState.Pending
    )

    private val transfers = ConcurrentHashMap<String, ActiveTransfer>()
    private val pendingMap = ConcurrentHashMap<String, PendingOfferEntry>()
    private val pendingJoins = ConcurrentHashMap<String, PendingJoinEntry>()
    private val inviteLock = Any()
    private var activeInvite: ActiveInvite? = null
    private val hubPulling = AtomicBoolean(false)

    var onServiceStateChanged: (() -> Unit)? = null

    /**
     * Automatically pulls pending buffered bundles addressed to this phone from online Fleet Hubs.
     */
    suspend fun pullPendingFromHubs(hubs: List<FerryPeer>) {
        val fk = store.fleetKey ?: return
        val onlineHubs = hubs.filter { it.online && it.fleetVerified && it.canBuffer }
        if (onlineHubs.isEmpty()) return
        if (!hubPulling.compareAndSet(false, true)) return
        try {
            for (hub in onlineHubs) {
                pullFromSingleHub(hub, fk)
            }
        } finally {
            hubPulling.set(false)
        }
    }

    private suspend fun pullFromSingleHub(hub: FerryPeer, fleetKey: FleetKey) {
        val sf = if (hub.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, hub.host) else null
        val client = FerryClient(
            host = hub.host,
            port = hub.port,
            deviceId = store.deviceId,
            fleetKey = fleetKey,
            timeoutSec = 120L,
            socketFactory = sf
        )
        val pending = runCatching { client.getHubPending() }.getOrNull() ?: return
        if (pending.bundles.isEmpty()) return

        for (bundle in pending.bundles) {
            val nowSec = System.currentTimeMillis() / 1000L
            val isTemp = bundle.destination is FerryDestination.Temporary
            val expiresAt = (bundle.destination as? FerryDestination.Temporary)?.let { nowSec + it.lifetime.seconds }
            val senderLabel = "${bundle.senderName} (via ${pending.hubName})"

            when (bundle.kind) {
                OfferKind.TEXT -> {
                    val text = bundle.text
                    if (text != null) {
                        val copied = writeClipboard(text)
                        var contentUri: String? = null
                        var localPath: String? = null
                        if (bundle.save || !copied) {
                            val tmpFile = File(context.cacheDir, ".ferry-hub-text-${FerryCrypto.randomHex(6)}.txt")
                            tmpFile.writeText(text)
                            val baseName = "ferry-text-$nowSec.txt"
                            if (isTemp) {
                                val dst = File(store.tempDirectory, baseName)
                                tmpFile.renameTo(dst)
                                localPath = dst.absolutePath
                            } else {
                                val (_, uriStr, pathStr) = store.publishToDownloads(tmpFile, baseName, "text/plain")
                                contentUri = uriStr
                                localPath = pathStr
                            }
                        }
                        val preview = text.lineSequence().firstOrNull().orEmpty().take(80).ifEmpty { "Text snippet" }
                        val rec = ReceivedRecord(
                            id = FerryCrypto.randomHex(8),
                            timestampEpochSec = nowSec,
                            senderName = senderLabel,
                            kind = "text",
                            title = preview,
                            contentUri = contentUri,
                            localPath = localPath,
                            mimeType = "text/plain",
                            textContent = text,
                            size = bundle.totalBytes,
                            isTemporary = isTemp,
                            expiresAtEpochSec = expiresAt
                        )
                        store.addReceived(rec)
                        _lastArrival.value = rec
                        onArrivalNotification?.invoke(rec)
                    }
                    runCatching { client.ackHubBundle(bundle.bundleId) }
                }
                OfferKind.FILES -> {
                    val stageDir = File(context.cacheDir, "ferry-hub-stage").apply { mkdirs() }
                    val staged = mutableListOf<Triple<String, File, Long>>()
                    var ok = true
                    var doneBytes = 0L
                    for ((idx, item) in bundle.items.withIndex()) {
                        _incomingTransfer.value = IncomingProgress(
                            senderName = senderLabel,
                            currentFile = item.path,
                            bytesReceived = doneBytes,
                            totalBytes = bundle.totalBytes.coerceAtLeast(1L),
                            bytesPerSecond = 0.0,
                            itemIndex = idx,
                            totalItems = bundle.items.size
                        )
                        val tmp = File(stageDir, ".ferry-hub-${bundle.bundleId.take(8)}-$idx-${FerryCrypto.randomHex(4)}")
                        val sz = runCatching {
                            client.downloadHubItemToFile(bundle.bundleId, item.index, item.sha256, tmp)
                        }.getOrNull()
                        if (sz == null) {
                            tmp.delete()
                            ok = false
                            break
                        }
                        doneBytes += sz
                        staged.add(Triple(item.path, tmp, sz))
                    }
                    _incomingTransfer.value = null
                    if (!ok) {
                        staged.forEach { it.second.delete() }
                        continue
                    }
                    for ((reqName, tmp, sz) in staged) {
                        val mime = guessMimeType(reqName)
                        val (savedName, uriStr, localPath) = if (isTemp) {
                            val dir = store.tempDirectory
                            var cand = FerryValidation.sanitizeFilename(reqName)
                            var dest = File(dir, cand)
                            for (attempt in 0 until 10_000) {
                                val c = FerryValidation.dedupName(cand, attempt)
                                val f = File(dir, c)
                                if (!f.exists()) {
                                    cand = c
                                    dest = f
                                    break
                                }
                            }
                            if (!tmp.renameTo(dest)) {
                                tmp.copyTo(dest, overwrite = true)
                                tmp.delete()
                            }
                            Triple(cand, null, dest.absolutePath)
                        } else {
                            store.publishToDownloads(tmp, reqName, mime)
                        }
                        val rec = ReceivedRecord(
                            id = FerryCrypto.randomHex(8),
                            timestampEpochSec = nowSec,
                            senderName = senderLabel,
                            kind = "file",
                            title = savedName,
                            contentUri = uriStr,
                            localPath = localPath,
                            mimeType = mime,
                            size = sz,
                            isTemporary = isTemp,
                            expiresAtEpochSec = expiresAt
                        )
                        store.addReceived(rec)
                        _lastArrival.value = rec
                        onArrivalNotification?.invoke(rec)
                    }
                    runCatching { client.ackHubBundle(bundle.bundleId) }
                }
                OfferKind.FOLDER -> {
                    val baseDir = if (isTemp) store.tempDirectory else store.inboxFallbackDirectory
                    val rootBase = FerryValidation.sanitizeFilename(bundle.rootName ?: "Folder")
                    var finalRootName = rootBase
                    var destRoot = File(baseDir, finalRootName)
                    for (attempt in 0 until 10_000) {
                        val cand = if (attempt == 0) rootBase else "$rootBase (${attempt + 1})"
                        val f = File(baseDir, cand)
                        if (!f.exists()) {
                            finalRootName = cand
                            destRoot = f
                            break
                        }
                    }
                    destRoot.mkdirs()
                    for (empty in bundle.emptyDirs) {
                        if (FerryValidation.isValidRelPath(empty)) {
                            File(destRoot, empty).mkdirs()
                        }
                    }
                    var ok = true
                    var doneBytes = 0L
                    for ((idx, item) in bundle.items.withIndex()) {
                        if (!FerryValidation.isValidRelPath(item.path)) {
                            ok = false
                            break
                        }
                        _incomingTransfer.value = IncomingProgress(
                            senderName = senderLabel,
                            currentFile = item.path,
                            bytesReceived = doneBytes,
                            totalBytes = bundle.totalBytes.coerceAtLeast(1L),
                            bytesPerSecond = 0.0,
                            itemIndex = idx,
                            totalItems = bundle.items.size
                        )
                        val target = File(destRoot, item.path)
                        target.parentFile?.mkdirs()
                        val sz = runCatching {
                            client.downloadHubItemToFile(bundle.bundleId, item.index, item.sha256, target)
                        }.getOrNull()
                        if (sz == null) {
                            ok = false
                            break
                        }
                        doneBytes += sz
                    }
                    _incomingTransfer.value = null
                    if (!ok) {
                        destRoot.deleteRecursively()
                        continue
                    }
                    val rec = ReceivedRecord(
                        id = FerryCrypto.randomHex(8),
                        timestampEpochSec = nowSec,
                        senderName = senderLabel,
                        kind = "folder",
                        title = "$finalRootName/ (${bundle.items.size} files)",
                        localPath = destRoot.absolutePath,
                        size = bundle.totalBytes,
                        isTemporary = isTemp,
                        expiresAtEpochSec = expiresAt
                    )
                    store.addReceived(rec)
                    _lastArrival.value = rec
                    onArrivalNotification?.invoke(rec)
                    runCatching { client.ackHubBundle(bundle.bundleId) }
                }
            }
        }
    }

    fun start() {
        if (_isRunning.value) return
        _lastError.value = null
        refreshLocalIps()
        store.sweepExpiredTemporary()

        try {
            val ssf = tlsIdentity.sslContext.serverSocketFactory
            val sock = try {
                (ssf.createServerSocket() as SSLServerSocket).apply {
                    reuseAddress = true
                    bind(InetSocketAddress(store.port))
                }
            } catch (_: Exception) {
                (ssf.createServerSocket() as SSLServerSocket).apply {
                    reuseAddress = true
                    bind(InetSocketAddress(0))
                }
            }
            serverSocket = sock
            _port.value = sock.localPort
            _isRunning.value = true
            onServiceStateChanged?.invoke()

            acceptThread = Thread({
                while (_isRunning.value && !sock.isClosed) {
                    try {
                        val client = sock.accept() as SSLSocket
                        client.tcpNoDelay = true
                        client.soTimeout = 20_000
                        executor.execute {
                            try {
                                handleConnection(client)
                            } catch (_: Throwable) {
                                // Client disconnected abruptly or non-TLS probe (e.g. Bonjour resolver)
                            }
                        }
                    } catch (_: SocketException) {
                        break
                    } catch (_: Throwable) {
                        // Continue accepting
                    }
                }
            }, "ferry-server-accept").apply {
                isDaemon = true
                start()
            }
        } catch (e: Exception) {
            _lastError.value = "Could not start receiver: ${e.message}"
            _isRunning.value = false
        }
    }

    fun stop() {
        _isRunning.value = false
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptThread = null
        _incomingTransfer.value = null
        onServiceStateChanged?.invoke()
    }

    fun refreshLocalIps() {
        _localIps.value = FerryDiscovery.enumerateLocalLanAndTailscaleIps(context)
    }

    fun isInvitingNow(): Boolean = synchronized(inviteLock) {
        val inv = activeInvite ?: return false
        if (System.currentTimeMillis() < inv.expiresAtMs && inv.failures < 5) {
            true
        } else {
            activeInvite = null
            _activeInvitePin.value = null
            _inviteExpiresAtMs.value = null
            false
        }
    }

    fun openInvite(minutes: Int = 5) {
        store.ensureFleetKey()
        val pin = FerryCrypto.randomPin()
        val expMs = System.currentTimeMillis() + minutes.coerceIn(1, 30) * 60_000L
        synchronized(inviteLock) {
            activeInvite = ActiveInvite(pin = pin, expiresAtMs = expMs)
        }
        _activeInvitePin.value = pin
        _inviteExpiresAtMs.value = expMs
        onServiceStateChanged?.invoke()
    }

    fun closeInvite() {
        synchronized(inviteLock) {
            activeInvite = null
        }
        _activeInvitePin.value = null
        _inviteExpiresAtMs.value = null
        onServiceStateChanged?.invoke()
    }

    fun respondToOffer(id: String, decision: OfferDecision) {
        val entry = pendingMap[id] ?: return
        if (entry.state !is PendingState.Pending) return
        if (decision == OfferDecision.DECLINE) {
            entry.state = PendingState.Rejected
            publishPendingOffers()
            return
        }
        val fleetToken = if (decision == OfferDecision.ACCEPT_AND_TRUST) {
            store.ensureFleetKey().token
        } else null

        val (status, resp) = acceptOfferIntoTransfer(id, entry.offer)
        entry.state = if (status == 200 && resp != null) {
            when (resp.status) {
                "accepted" -> PendingState.Accepted(resp.uploadToken.orEmpty(), fleetToken)
                "completed" -> PendingState.Completed(resp.clipboard ?: false, resp.savedAs, fleetToken)
                else -> PendingState.Rejected
            }
        } else {
            PendingState.Rejected
        }
        publishPendingOffers()
    }

    private fun publishPendingOffers() {
        val now = System.currentTimeMillis()
        val list = pendingMap.entries
            .filter { it.value.state is PendingState.Pending && it.value.expiresAtMs > now }
            .map { (id, e) ->
                PendingIncomingOffer(
                    id = id,
                    senderName = e.offer.senderName,
                    senderDeviceId = e.senderDeviceId,
                    kind = e.offer.kind,
                    summary = e.summary,
                    destinationLabel = e.offer.destination.label,
                    totalBytes = e.totalBytes
                )
            }
            .sortedBy { it.createdAtMs }
        _pendingOffers.value = list
    }

    fun respondToJoinRequest(requestId: String, approve: Boolean) {
        val entry = pendingJoins[requestId] ?: return
        if (entry.state !is PendingJoinState.Pending) return
        if (!approve) {
            entry.state = PendingJoinState.Rejected
            publishPendingJoins()
            return
        }
        val fk = store.fleetKey ?: run {
            entry.state = PendingJoinState.Rejected
            publishPendingJoins()
            return
        }
        val bundle = FleetBundle(
            fleetKeyHex = fk.hex,
            fleetName = store.effectiveFleetName,
            fleetVisible = store.fleetVisible,
            knownPeers = collectKnownFleetPeers()
        )
        val plaintext = FerryJson.encodeToString(bundle).toByteArray(Charsets.UTF_8)
        val (serverPriv, serverPub) = FerryCrypto.generateX25519KeyPair()
        val salt = FerryCrypto.randomBytes(16)
        val shared = FerryCrypto.x25519SharedSecret(serverPriv, entry.clientEphemeralPub)
        val aeadKey = FerryCrypto.deriveFleetApproveKey(shared, salt, tlsIdentity.certFp, requestId)
        val (nonceHex, ctHex) = FerryCrypto.encryptFleetBundle(aeadKey, plaintext, tlsIdentity.certFp, requestId)

        entry.state = PendingJoinState.Approved(
            serverEphemeralPub = FerryCrypto.toHex(serverPub),
            salt = FerryCrypto.toHex(salt),
            nonce = nonceHex,
            ciphertext = ctHex
        )
        publishPendingJoins()
    }

    private fun publishPendingJoins() {
        val now = System.currentTimeMillis()
        val list = pendingJoins.entries
            .filter { it.value.state is PendingJoinState.Pending && it.value.expiresAtMs > now }
            .map { (id, e) ->
                PendingJoinRequestUi(
                    requestId = id,
                    deviceId = e.deviceId,
                    name = e.name,
                    platform = e.platform,
                    safetyCode = e.safetyCode
                )
            }
            .sortedBy { it.createdAtMs }
        _pendingJoinRequests.value = list
    }

    private fun collectKnownFleetPeers(): List<FleetPeerInfo> {
        refreshLocalIps()
        val list = mutableListOf<FleetPeerInfo>()
        list.add(
            FleetPeerInfo(
                deviceId = store.deviceId,
                name = store.deviceName,
                platform = "android",
                endpoints = _localIps.value.map { "$it:${_port.value}" }
            )
        )
        for (cached in store.current.cachedPeers.values) {
            if (cached.deviceId == store.deviceId) continue
            list.add(
                FleetPeerInfo(
                    deviceId = cached.deviceId,
                    name = cached.name,
                    platform = cached.platform,
                    endpoints = cached.endpoints
                )
            )
        }
        return list
    }

    // MARK: - HTTP/1.1 Keep-Alive Request Handler

    private fun handleConnection(socket: SSLSocket) {
        try {
            socket.use { sock ->
                val input = BufferedInputStream(sock.inputStream, 64 * 1024)
                val output = BufferedOutputStream(sock.outputStream, 64 * 1024)
                while (_isRunning.value && !sock.isClosed) {
                    val requestLine = readAsciiLine(input) ?: break
                    if (requestLine.isEmpty()) continue
                    val parts = requestLine.split(' ')
                    if (parts.size < 2) break
                    val method = parts[0].uppercase()
                    val rawTarget = parts[1]
                    val qIdx = rawTarget.indexOf('?')
                    val path = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
                    val query = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else null

                    val headers = mutableMapOf<String, String>()
                    while (true) {
                        val line = readAsciiLine(input) ?: return
                        if (line.isEmpty()) break
                        val colon = line.indexOf(':')
                        if (colon > 0) {
                            val k = line.substring(0, colon).trim().lowercase()
                            val v = line.substring(colon + 1).trim()
                            headers[k] = v
                        }
                    }

                    val contentLength = headers["content-length"]?.toLongOrNull() ?: 0L
                    val closeConn = headers["connection"]?.equals("close", ignoreCase = true) == true
                    if (method == "PUT") {
                        runCatching { sock.soTimeout = 120_000 }
                    }

                    val (status, respJson) = route(method, path, query, headers, contentLength, input)
                    writeJsonResponse(output, status, respJson, keepAlive = !closeConn)
                    if (method == "PUT") {
                        runCatching { sock.soTimeout = 20_000 }
                    }
                    if (closeConn) break
                }
            }
        } catch (_: Throwable) {
            // Normal on abrupt client disconnect, keep-alive timeout, or raw TCP Bonjour probe
            runCatching { socket.close() }
        }
    }

    private fun readAsciiLine(input: InputStream): String? {
        val baos = ByteArrayOutputStream(128)
        while (true) {
            val b = input.read()
            if (b == -1) {
                return if (baos.size() == 0) null else baos.toString(Charsets.ISO_8859_1.name())
            }
            if (b == '\n'.code) {
                val arr = baos.toByteArray()
                val len = if (arr.isNotEmpty() && arr[arr.size - 1] == '\r'.code.toByte()) arr.size - 1 else arr.size
                return String(arr, 0, len, Charsets.ISO_8859_1)
            }
            if (baos.size() > 8192) return null
            baos.write(b)
        }
    }

    private fun readBoundedBody(input: InputStream, contentLength: Long): ByteArray? {
        if (contentLength < 0 || contentLength > FerryConstants.MAX_JSON_BYTES) return null
        val len = contentLength.toInt()
        val buf = ByteArray(len)
        var off = 0
        while (off < len) {
            val n = input.read(buf, off, len - off)
            if (n <= 0) return null
            off += n
        }
        return buf
    }

    private fun drainRemaining(input: InputStream, remaining: Long) {
        var left = remaining
        val skipBuf = ByteArray(16 * 1024)
        while (left > 0) {
            val n = input.read(skipBuf, 0, minOf(left, skipBuf.size.toLong()).toInt())
            if (n <= 0) break
            left -= n
        }
    }

    private fun writeJsonResponse(output: OutputStream, status: Int, jsonBody: String, keepAlive: Boolean) {
        val bodyBytes = jsonBody.toByteArray(Charsets.UTF_8)
        val reason = when (status) {
            200 -> "OK"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            403 -> "Forbidden"
            404 -> "Not Found"
            409 -> "Conflict"
            413 -> "Payload Too Large"
            else -> "Error"
        }
        val head = buildString {
            append("HTTP/1.1 ").append(status).append(' ').append(reason).append("\r\n")
            append("Content-Type: application/json\r\n")
            append("Content-Length: ").append(bodyBytes.size).append("\r\n")
            append("Connection: ").append(if (keepAlive) "keep-alive" else "close").append("\r\n")
            append("\r\n")
        }
        output.write(head.toByteArray(Charsets.ISO_8859_1))
        output.write(bodyBytes)
        output.flush()
    }

    private fun errJson(msg: String): String = FerryJson.encodeToString(ErrorResponse(msg))

    // MARK: - Router

    private fun route(
        method: String,
        path: String,
        query: String?,
        headers: Map<String, String>,
        contentLength: Long,
        input: InputStream
    ): Pair<Int, String> {
        if (method == "GET" && path == "/v2/info") {
            return handleInfo(query)
        }
        if (method == "POST" && path == "/v2/join/start") {
            val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Invalid request body")
            return handleJoinStart(body)
        }
        if (method == "POST" && path == "/v2/join/finish") {
            val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Invalid request body")
            return handleJoinFinish(body)
        }
        if (method == "POST" && path == "/v2/fleet/join-request") {
            val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Invalid request body")
            return handleFleetJoinRequest(body)
        }
        if (path.startsWith("/v2/fleet/join-request/")) {
            val segs = path.removePrefix("/v2/fleet/join-request/").split('/')
            when {
                method == "GET" && segs.size == 2 && segs[1] == "status" ->
                    return handleFleetJoinStatus(segs[0], headers)
                method == "DELETE" && segs.size == 1 ->
                    return handleFleetJoinCancel(segs[0], headers)
            }
        }

        val (trustErr, trust) = verifyTrust(method, path, headers)
        if (trustErr != null) {
            if (contentLength > 0) drainRemaining(input, contentLength)
            return trustErr
        }

        if ((method == "GET" || method == "POST") && path == "/v2/fleet/peers") {
            if (trust != AuthTrust.FLEET) {
                if (contentLength > 0) drainRemaining(input, contentLength)
                return 403 to errJson("Fleet authentication required")
            }
            if (method == "POST") {
                val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Body too large")
                val syncReq = runCatching {
                    FerryJson.decodeFromString<FleetPeersSyncRequest>(String(body, Charsets.UTF_8))
                }.getOrNull()
                if (syncReq != null && syncReq.peers.isNotEmpty()) {
                    store.mergeFleetPeers(
                        FleetPeersResponse(
                            fleetName = store.effectiveFleetName,
                            fleetVisible = store.fleetVisible,
                            peers = syncReq.peers
                        ),
                        authoritativeDeviceId = headers["x-ferry-device-id"]
                    )
                }
            }
            return 200 to FerryJson.encodeToString(
                FleetPeersResponse(
                    fleetName = store.effectiveFleetName,
                    fleetVisible = store.fleetVisible,
                    peers = collectKnownFleetPeers()
                )
            )
        }

        if (method == "POST" && path == "/v2/offers") {
            val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Invalid offer payload")
            val offer = runCatching {
                FerryJson.decodeFromString<OfferRequest>(String(body, Charsets.UTF_8))
            }.getOrElse { return 400 to errJson("Invalid JSON: ${it.message}") }
            val senderDeviceId = headers["x-ferry-device-id"].orEmpty()
            return when {
                trust == AuthTrust.FLEET || store.policy == FerryPolicy.OPEN -> {
                    val (code, resp) = acceptOfferIntoTransfer(FerryCrypto.randomHex(16), offer)
                    if (code == 200 && resp != null) 200 to FerryJson.encodeToString(resp)
                    else code to errJson("Offer rejected")
                }
                store.policy == FerryPolicy.ASK -> handlePendingOffer(senderDeviceId, offer)
                else -> 403 to errJson("This phone only accepts Fleet devices. Join its Fleet or set policy to Ask.")
            }
        }

        if (path.startsWith("/v2/transfers/")) {
            val segs = path.removePrefix("/v2/transfers/").split('/')
            when {
                method == "GET" && segs.size == 2 && segs[1] == "status" ->
                    return handleTransferStatus(segs[0], headers)
                method == "PUT" && segs.size == 3 && segs[1] == "items" -> {
                    val idx = segs[2].toIntOrNull() ?: return 400 to errJson("Invalid item index")
                    return handleUploadItem(segs[0], idx, headers, contentLength, input)
                }
                method == "POST" && segs.size == 2 && segs[1] == "commit" -> {
                    val body = readBoundedBody(input, contentLength) ?: return 400 to errJson("Invalid commit body")
                    return handleCommit(segs[0], headers, body)
                }
                method == "DELETE" && segs.size == 1 ->
                    return handleCancel(segs[0], headers)
            }
        }

        if (contentLength > 0) drainRemaining(input, contentLength)
        return 404 to errJson("Unknown Ferry endpoint")
    }

    private fun verifyTrust(
        method: String,
        path: String,
        headers: Map<String, String>
    ): Pair<Pair<Int, String>?, AuthTrust> {
        val devId = headers["x-ferry-device-id"].orEmpty()
        if (devId.isNotEmpty() && devId in store.current.blockedDevices) {
            return (403 to errJson("This device is blocked by the receiver")) to AuthTrust.UNAUTHENTICATED
        }
        val fk = store.fleetKey ?: return null to AuthTrust.UNAUTHENTICATED
        val authHex = headers["x-ferry-auth"] ?: return null to AuthTrust.UNAUTHENTICATED
        val ts = headers["x-ferry-timestamp"]?.toLongOrNull() ?: return null to AuthTrust.UNAUTHENTICATED
        val nonce = headers["x-ferry-nonce"] ?: return null to AuthTrust.UNAUTHENTICATED
        val now = System.currentTimeMillis() / 1000L
        if (kotlin.math.abs(now - ts) > 300L) {
            return (401 to errJson("Clock skew too large")) to AuthTrust.UNAUTHENTICATED
        }
        val ok = fk.verifyClientAuth(tlsIdentity.certFp, method, path, devId, ts, nonce, authHex)
        return null to if (ok) AuthTrust.FLEET else AuthTrust.UNAUTHENTICATED
    }

    private fun handleInfo(query: String?): Pair<Int, String> {
        val nonce = query?.split('&')
            ?.mapNotNull { part ->
                val idx = part.indexOf('=')
                if (idx > 0) part.substring(0, idx) to part.substring(idx + 1) else null
            }
            ?.firstOrNull { it.first == "nonce" }?.second
        val fk = store.fleetKey
        val proof = if (fk != null && nonce != null && nonce.length in 1..128) {
            fk.serverProof(tlsIdentity.certFp, store.deviceId, nonce)
        } else null
        val visible = fk != null && store.fleetVisible
        refreshLocalIps()

        val info = InfoResponse(
            version = FerryConstants.PROTOCOL_VERSION,
            deviceId = store.deviceId,
            name = store.deviceName,
            platform = "android",
            certFp = tlsIdentity.certFp,
            fleetId = if (visible || proof != null) fk?.fleetId else null,
            fleetName = if (visible) store.effectiveFleetName else null,
            fleetVisible = visible,
            canApproveJoins = visible && store.canApproveJoins,
            canBuffer = false,
            ips = _localIps.value,
            folders = listOf("Inbox"),
            temporary = true,
            policy = store.policy,
            inviting = isInvitingNow(),
            serverProof = proof
        )
        return 200 to FerryJson.encodeToString(info)
    }

    private fun handleFleetJoinRequest(body: ByteArray): Pair<Int, String> {
        val fk = store.fleetKey ?: return 403 to errJson("This phone is not in a Fleet yet")
        if (!store.fleetVisible || !store.canApproveJoins) {
            return 403 to errJson("This phone does not accept Fleet join requests")
        }
        val req = runCatching {
            FerryJson.decodeFromString<FleetJoinRequest>(String(body, Charsets.UTF_8))
        }.getOrElse { return 400 to errJson("Invalid JSON") }
        if (req.deviceId in store.current.blockedDevices) {
            return 403 to errJson("This device is blocked")
        }
        val pubBytes = FerryCrypto.fromHex(req.clientEphemeralPub)
            ?: return 400 to errJson("Invalid client key")
        if (pubBytes.size != 32) return 400 to errJson("Invalid client key length")

        val reqId = if (req.requestId.length in 8..64) req.requestId else FerryCrypto.randomHex(16)
        val statusToken = FerryCrypto.randomHex(16)
        val safetyCode = FerryCrypto.joinSafetyCode(req.clientEphemeralPub, fk.fleetId)

        pendingJoins[reqId] = PendingJoinEntry(
            statusToken = statusToken,
            deviceId = req.deviceId,
            name = req.name,
            platform = req.platform,
            clientEphemeralPub = pubBytes,
            safetyCode = safetyCode,
            expiresAtMs = System.currentTimeMillis() + 120_000L
        )
        publishPendingJoins()
        onPendingJoinNotification?.invoke(
            PendingJoinRequestUi(
                requestId = reqId,
                deviceId = req.deviceId,
                name = req.name,
                platform = req.platform,
                safetyCode = safetyCode
            )
        )
        return 200 to FerryJson.encodeToString(
            FleetJoinRequestResponse(
                status = "pending",
                requestId = reqId,
                statusToken = statusToken,
                safetyCode = safetyCode,
                pollAfterMs = 500L
            )
        )
    }

    private fun handleFleetJoinStatus(requestId: String, headers: Map<String, String>): Pair<Int, String> {
        val entry = pendingJoins[requestId] ?: return 404 to errJson("Join request not found")
        val token = headers["x-ferry-upload-token"].orEmpty()
        val devId = headers["x-ferry-device-id"].orEmpty()
        val authorized = (token.isNotEmpty() && FerryCrypto.constantTimeEqualHex(entry.statusToken, token)) ||
            (entry.deviceId.isNotEmpty() && entry.deviceId == devId)
        if (!authorized) return 403 to errJson("Not authorized")

        if (entry.state is PendingJoinState.Pending && System.currentTimeMillis() >= entry.expiresAtMs) {
            entry.state = PendingJoinState.Rejected
            publishPendingJoins()
        }
        val resp = when (val st = entry.state) {
            is PendingJoinState.Pending -> FleetJoinStatusResponse(status = "pending")
            is PendingJoinState.Approved -> FleetJoinStatusResponse(
                status = "approved",
                serverEphemeralPub = st.serverEphemeralPub,
                salt = st.salt,
                nonce = st.nonce,
                ciphertext = st.ciphertext
            )
            is PendingJoinState.Rejected -> FleetJoinStatusResponse(status = "rejected")
        }
        if (entry.state !is PendingJoinState.Pending) {
            pendingJoins.remove(requestId)
        }
        return 200 to FerryJson.encodeToString(resp)
    }

    private fun handleFleetJoinCancel(requestId: String, headers: Map<String, String>): Pair<Int, String> {
        val entry = pendingJoins[requestId]
        if (entry != null) {
            val token = headers["x-ferry-upload-token"].orEmpty()
            val devId = headers["x-ferry-device-id"].orEmpty()
            val authorized = (token.isNotEmpty() && FerryCrypto.constantTimeEqualHex(entry.statusToken, token)) ||
                (entry.deviceId.isNotEmpty() && entry.deviceId == devId)
            if (!authorized) return 403 to errJson("Not authorized")
            pendingJoins.remove(requestId)
            publishPendingJoins()
        }
        return 200 to """{"status":"cancelled"}"""
    }

    private fun summarizeOffer(offer: OfferRequest): Pair<String, Long> = when (offer.kind) {
        OfferKind.TEXT -> {
            val txt = offer.text.orEmpty()
            val preview = txt.lineSequence().firstOrNull().orEmpty().take(60)
            val label = if (preview.isEmpty()) "Text (${FerryValidation.humanBytes(txt.length.toLong())})" else "“$preview”"
            label to txt.toByteArray(Charsets.UTF_8).size.toLong()
        }
        OfferKind.FILES -> {
            val total = offer.items.sumOf { it.size }
            val label = when {
                offer.items.size == 1 -> "${offer.items[0].path} (${FerryValidation.humanBytes(total)})"
                offer.items.isNotEmpty() -> "${offer.items[0].path} + ${offer.items.size - 1} more (${FerryValidation.humanBytes(total)})"
                else -> "Files"
            }
            label to total
        }
        OfferKind.FOLDER -> {
            val total = offer.items.sumOf { it.size }
            val root = offer.rootName ?: "Folder"
            "$root/ (${offer.items.size} files, ${FerryValidation.humanBytes(total)})" to total
        }
    }

    private fun handlePendingOffer(senderDeviceId: String, offer: OfferRequest): Pair<Int, String> {
        val transferId = FerryCrypto.randomHex(16)
        val statusToken = FerryCrypto.randomHex(16)
        val (summary, totalBytes) = summarizeOffer(offer)
        val entry = PendingOfferEntry(
            statusToken = statusToken,
            senderDeviceId = senderDeviceId,
            offer = offer,
            summary = summary,
            totalBytes = totalBytes,
            expiresAtMs = System.currentTimeMillis() + 120_000L
        )
        pendingMap[transferId] = entry
        publishPendingOffers()
        onPendingOfferNotification?.invoke(
            PendingIncomingOffer(
                id = transferId,
                senderName = offer.senderName,
                senderDeviceId = senderDeviceId,
                kind = offer.kind,
                summary = summary,
                destinationLabel = offer.destination.label,
                totalBytes = totalBytes
            )
        )
        return 200 to FerryJson.encodeToString(
            OfferResponse(
                status = "pending",
                transferId = transferId,
                pollAfterMs = 500L,
                statusToken = statusToken
            )
        )
    }

    private fun acceptOfferIntoTransfer(transferId: String, offer: OfferRequest): Pair<Int, OfferResponse?> {
        when (offer.kind) {
            OfferKind.TEXT -> {
                val text = offer.text ?: return 400 to null
                if (text.toByteArray(Charsets.UTF_8).size > FerryConstants.MAX_TEXT_BYTES) {
                    return 413 to null
                }
                val copied = writeClipboard(text)
                var savedAs: String? = null
                var contentUri: String? = null
                var localPath: String? = null
                val nowSec = System.currentTimeMillis() / 1000L
                val isTemp = offer.destination is FerryDestination.Temporary
                val expiresAt = (offer.destination as? FerryDestination.Temporary)?.let { nowSec + it.lifetime.seconds }

                if (offer.save || !copied) {
                    val tmpFile = File(context.cacheDir, ".ferry-text-${FerryCrypto.randomHex(6)}.txt")
                    tmpFile.writeText(text)
                    val baseName = "ferry-text-$nowSec.txt"
                    if (isTemp) {
                        val dst = File(store.tempDirectory, baseName)
                        tmpFile.renameTo(dst)
                        savedAs = dst.name
                        localPath = dst.absolutePath
                    } else {
                        val (name, uriStr, pathStr) = store.publishToDownloads(tmpFile, baseName, "text/plain")
                        savedAs = name
                        contentUri = uriStr
                        localPath = pathStr
                    }
                }
                val preview = text.lineSequence().firstOrNull().orEmpty().take(80).ifEmpty { "Text snippet" }
                val rec = ReceivedRecord(
                    id = FerryCrypto.randomHex(8),
                    timestampEpochSec = nowSec,
                    senderName = offer.senderName,
                    kind = "text",
                    title = preview,
                    contentUri = contentUri,
                    localPath = localPath,
                    mimeType = "text/plain",
                    textContent = text,
                    size = text.toByteArray(Charsets.UTF_8).size.toLong(),
                    isTemporary = isTemp,
                    expiresAtEpochSec = expiresAt
                )
                store.addReceived(rec)
                _lastArrival.value = rec
                onArrivalNotification?.invoke(rec)
                return 200 to OfferResponse(status = "completed", clipboard = copied, savedAs = savedAs)
            }
            OfferKind.FILES -> {
                if (offer.items.isEmpty() || offer.items.size > FerryConstants.MAX_FOLDER_ITEMS) return 400 to null
                for (it in offer.items) {
                    if (!FerryValidation.isValidFilename(it.path)) return 400 to null
                }
                val uploadToken = FerryCrypto.randomHex(16)
                val slots = offer.items.map { StagedSlot(it.path, it.size) }
                transfers[transferId] = ActiveTransfer(
                    uploadToken = uploadToken,
                    senderName = offer.senderName,
                    destination = offer.destination,
                    isFolder = false,
                    rootName = null,
                    slots = slots,
                    totalBytes = slots.sumOf { it.expectedSize }
                )
                return 200 to OfferResponse(status = "accepted", transferId = transferId, uploadToken = uploadToken)
            }
            OfferKind.FOLDER -> {
                val root = offer.rootName ?: return 400 to null
                if (!FerryValidation.isValidFilename(root)) return 400 to null
                if (offer.items.size > FerryConstants.MAX_FOLDER_ITEMS) return 400 to null
                for (it in offer.items) {
                    if (!FerryValidation.isValidRelPath(it.path)) return 400 to null
                }
                val uploadToken = FerryCrypto.randomHex(16)
                val slots = offer.items.map { StagedSlot(it.path, it.size) }
                transfers[transferId] = ActiveTransfer(
                    uploadToken = uploadToken,
                    senderName = offer.senderName,
                    destination = offer.destination,
                    isFolder = true,
                    rootName = root,
                    slots = slots,
                    totalBytes = slots.sumOf { it.expectedSize }
                )
                return 200 to OfferResponse(status = "accepted", transferId = transferId, uploadToken = uploadToken)
            }
        }
    }

    private fun handleUploadItem(
        transferId: String,
        index: Int,
        headers: Map<String, String>,
        contentLength: Long,
        input: InputStream
    ): Pair<Int, String> {
        val transfer = transfers[transferId] ?: run {
            drainRemaining(input, contentLength)
            return 404 to errJson("Unknown or expired transfer")
        }
        val token = headers["x-ferry-upload-token"].orEmpty()
        if (!FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token)) {
            drainRemaining(input, contentLength)
            return 403 to errJson("Invalid upload token")
        }
        val slot = transfer.slots.getOrNull(index) ?: run {
            drainRemaining(input, contentLength)
            return 400 to errJson("Item index out of range")
        }
        if (contentLength != slot.expectedSize) {
            drainRemaining(input, contentLength)
            return 400 to errJson("Content-Length mismatch")
        }

        val stageDir = File(context.cacheDir, "ferry-stage").apply { mkdirs() }
        val tmpFile = File(stageDir, ".ferry-${transferId.take(8)}-$index-${FerryCrypto.randomHex(4)}")

        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        var received = 0L
        val itemStartMs = System.currentTimeMillis()
        var lastEmitMs = 0L
        var winStartMs = itemStartMs
        var winBytes = 0L
        var smoothedBps = 0.0

        try {
            FileOutputStream(tmpFile).use { fos ->
                BufferedOutputStream(fos, 1024 * 1024).use { bos ->
                    while (received < slot.expectedSize) {
                        val toRead = minOf(buf.size.toLong(), slot.expectedSize - received).toInt()
                        val n = input.read(buf, 0, toRead)
                        if (n <= 0) {
                            tmpFile.delete()
                            _incomingTransfer.value = null
                            return 400 to errJson("Unexpected EOF during upload")
                        }
                        md.update(buf, 0, n)
                        bos.write(buf, 0, n)
                        received += n

                        val now = System.currentTimeMillis()
                        if (now - lastEmitMs >= 150L || received >= slot.expectedSize) {
                            lastEmitMs = now
                            val dtSec = (now - winStartMs) / 1000.0
                            if (dtSec >= 0.35) {
                                val inst = (received - winBytes) / dtSec
                                smoothedBps = if (smoothedBps == 0.0) inst else smoothedBps * 0.3 + inst * 0.7
                                winStartMs = now
                                winBytes = received
                            }
                            val bps = if (smoothedBps > 0.0) {
                                smoothedBps
                            } else {
                                received / ((now - itemStartMs) / 1000.0).coerceAtLeast(0.05)
                            }
                            _incomingTransfer.value = IncomingProgress(
                                senderName = transfer.senderName,
                                currentFile = slot.requestedName,
                                bytesReceived = transfer.completedBytes + received,
                                totalBytes = transfer.totalBytes,
                                bytesPerSecond = bps,
                                itemIndex = index,
                                totalItems = transfer.slots.size
                            )
                        }
                    }
                    bos.flush()
                    fos.fd.sync()
                }
            }
        } catch (e: Exception) {
            tmpFile.delete()
            _incomingTransfer.value = null
            return 500 to errJson("Disk write error: ${e.message}")
        }

        val shaHex = FerryCrypto.toHex(md.digest())
        slot.stagedFile = tmpFile
        slot.sha256 = shaHex
        transfer.completedBytes += slot.expectedSize
        return 200 to FerryJson.encodeToString(
            ItemUploadResponse(index = index, size = slot.expectedSize, sha256 = shaHex)
        )
    }

    private fun handleCommit(
        transferId: String,
        headers: Map<String, String>,
        body: ByteArray
    ): Pair<Int, String> {
        val transfer = transfers[transferId] ?: return 404 to errJson("Unknown or expired transfer")
        val token = headers["x-ferry-upload-token"].orEmpty()
        if (!FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token)) {
            return 403 to errJson("Invalid upload token")
        }
        val req = runCatching {
            FerryJson.decodeFromString<CommitRequest>(String(body, Charsets.UTF_8))
        }.getOrElse { return 400 to errJson("Invalid commit JSON") }

        val expectedHashes = req.items.associate { it.index to it.sha256 }
        if (expectedHashes.size != transfer.slots.size) {
            return 400 to errJson("Commit item count mismatch")
        }
        for ((idx, slot) in transfer.slots.withIndex()) {
            if (slot.stagedFile == null || slot.sha256 == null) {
                return 400 to errJson("Item $idx not uploaded")
            }
            if (expectedHashes[idx] != slot.sha256) {
                return 400 to errJson("SHA-256 mismatch on item $idx")
            }
        }

        transfers.remove(transferId)
        _incomingTransfer.value = null

        val nowSec = System.currentTimeMillis() / 1000L
        val isTemp = transfer.destination is FerryDestination.Temporary
        val expiresAt = (transfer.destination as? FerryDestination.Temporary)?.let { nowSec + it.lifetime.seconds }
        val savedItems = mutableListOf<SavedItem>()

        if (!transfer.isFolder) {
            for (slot in transfer.slots) {
                val staged = slot.stagedFile!!
                val mime = guessMimeType(slot.requestedName)
                val (savedName, uriStr, localPath) = if (isTemp) {
                    val dir = store.tempDirectory
                    var cand = slot.requestedName
                    var dest = File(dir, cand)
                    for (attempt in 0 until 10_000) {
                        val c = FerryValidation.dedupName(slot.requestedName, attempt)
                        val f = File(dir, c)
                        if (!f.exists()) {
                            cand = c
                            dest = f
                            break
                        }
                    }
                    if (!staged.renameTo(dest)) {
                        staged.copyTo(dest, overwrite = true)
                        staged.delete()
                    }
                    Triple(cand, null, dest.absolutePath)
                } else {
                    store.publishToDownloads(staged, slot.requestedName, mime)
                }

                savedItems.add(
                    SavedItem(
                        requested = slot.requestedName,
                        savedAs = savedName,
                        size = slot.expectedSize,
                        sha256 = slot.sha256!!,
                        expires = expiresAt
                    )
                )
                val rec = ReceivedRecord(
                    id = FerryCrypto.randomHex(8),
                    timestampEpochSec = nowSec,
                    senderName = transfer.senderName,
                    kind = "file",
                    title = savedName,
                    contentUri = uriStr,
                    localPath = localPath,
                    mimeType = mime,
                    size = slot.expectedSize,
                    isTemporary = isTemp,
                    expiresAtEpochSec = expiresAt
                )
                store.addReceived(rec)
                _lastArrival.value = rec
                onArrivalNotification?.invoke(rec)
            }
        } else {
            val baseDir = if (isTemp) store.tempDirectory else store.inboxFallbackDirectory
            val rootBase = transfer.rootName ?: "Folder"
            var finalRootName = rootBase
            var destRoot = File(baseDir, finalRootName)
            for (attempt in 0 until 10_000) {
                val cand = if (attempt == 0) rootBase else "$rootBase (${attempt + 1})"
                val f = File(baseDir, cand)
                if (!f.exists()) {
                    finalRootName = cand
                    destRoot = f
                    break
                }
            }
            destRoot.mkdirs()
            for (slot in transfer.slots) {
                val staged = slot.stagedFile!!
                val target = File(destRoot, slot.requestedName)
                target.parentFile?.mkdirs()
                if (!staged.renameTo(target)) {
                    staged.copyTo(target, overwrite = true)
                    staged.delete()
                }
                savedItems.add(
                    SavedItem(
                        requested = slot.requestedName,
                        savedAs = "$finalRootName/${slot.requestedName}",
                        size = slot.expectedSize,
                        sha256 = slot.sha256!!,
                        expires = expiresAt
                    )
                )
            }
            val rec = ReceivedRecord(
                id = FerryCrypto.randomHex(8),
                timestampEpochSec = nowSec,
                senderName = transfer.senderName,
                kind = "folder",
                title = "$finalRootName/ (${savedItems.size} files)",
                localPath = destRoot.absolutePath,
                size = transfer.totalBytes,
                isTemporary = isTemp,
                expiresAtEpochSec = expiresAt
            )
            store.addReceived(rec)
            _lastArrival.value = rec
            onArrivalNotification?.invoke(rec)
        }

        return 200 to FerryJson.encodeToString(CommitResponse(status = "committed", saved = savedItems))
    }

    private fun handleCancel(transferId: String, headers: Map<String, String>): Pair<Int, String> {
        val transfer = transfers[transferId] ?: return 404 to errJson("Transfer not found")
        val token = headers["x-ferry-upload-token"].orEmpty()
        if (!FerryCrypto.constantTimeEqualHex(transfer.uploadToken, token)) {
            return 403 to errJson("Invalid upload token")
        }
        transfers.remove(transferId)
        for (slot in transfer.slots) {
            slot.stagedFile?.delete()
        }
        _incomingTransfer.value = null
        return 200 to """{"status":"cancelled"}"""
    }

    private fun handleTransferStatus(transferId: String, headers: Map<String, String>): Pair<Int, String> {
        val token = headers["x-ferry-upload-token"].orEmpty()
        val devId = headers["x-ferry-device-id"].orEmpty()
        val entry = pendingMap[transferId]
        if (entry != null) {
            val authorized = (token.isNotEmpty() && FerryCrypto.constantTimeEqualHex(entry.statusToken, token)) ||
                (entry.senderDeviceId.isNotEmpty() && entry.senderDeviceId == devId)
            if (!authorized) return 403 to errJson("Not authorized")
            if (entry.state is PendingState.Pending && System.currentTimeMillis() >= entry.expiresAtMs) {
                entry.state = PendingState.Rejected
                publishPendingOffers()
            }
            val resp = when (val st = entry.state) {
                is PendingState.Pending -> TransferStatusResponse(status = "pending")
                is PendingState.Accepted -> TransferStatusResponse(
                    status = "accepted",
                    uploadToken = st.uploadToken,
                    fleetToken = st.fleetToken
                )
                is PendingState.Completed -> TransferStatusResponse(
                    status = "completed",
                    clipboard = st.clipboard,
                    savedAs = st.savedAs,
                    fleetToken = st.fleetToken
                )
                is PendingState.Rejected -> TransferStatusResponse(status = "rejected")
            }
            if (entry.state !is PendingState.Pending) {
                pendingMap.remove(transferId)
            }
            return 200 to FerryJson.encodeToString(resp)
        }
        return if (transfers.containsKey(transferId)) {
            200 to FerryJson.encodeToString(TransferStatusResponse(status = "accepted"))
        } else {
            404 to errJson("Transfer not found")
        }
    }

    private fun handleJoinStart(body: ByteArray): Pair<Int, String> {
        val req = runCatching {
            FerryJson.decodeFromString<JoinStartRequest>(String(body, Charsets.UTF_8))
        }.getOrElse { return 400 to errJson("Invalid JSON") }
        val clientPub = FerryCrypto.fromHex(req.clientEphemeralPub)
            ?: return 400 to errJson("Invalid client ephemeral key")
        if (clientPub.size != 32) return 400 to errJson("Invalid client key length")

        return synchronized(inviteLock) {
            val inv = activeInvite ?: return 403 to errJson("No active invite window")
            if (System.currentTimeMillis() >= inv.expiresAtMs || inv.failures >= 5) {
                activeInvite = null
                _activeInvitePin.value = null
                _inviteExpiresAtMs.value = null
                return 403 to errJson("Invite window expired or locked")
            }
            val (serverPriv, serverPub) = FerryCrypto.generateX25519KeyPair()
            val salt = FerryCrypto.randomBytes(16)
            val shared = FerryCrypto.x25519SharedSecret(serverPriv, clientPub)
            val sessionId = FerryCrypto.randomHex(16)
            inv.sessions[sessionId] = JoinSession(shared = shared, salt = salt)
            200 to FerryJson.encodeToString(
                JoinStartResponse(
                    sessionId = sessionId,
                    serverEphemeralPub = FerryCrypto.toHex(serverPub),
                    salt = FerryCrypto.toHex(salt)
                )
            )
        }
    }

    private fun handleJoinFinish(body: ByteArray): Pair<Int, String> {
        val req = runCatching {
            FerryJson.decodeFromString<JoinFinishRequest>(String(body, Charsets.UTF_8))
        }.getOrElse { return 400 to errJson("Invalid JSON") }
        val fleetKey = store.fleetKey ?: return 500 to errJson("Fleet key unavailable")

        return synchronized(inviteLock) {
            val inv = activeInvite ?: return 403 to errJson("No active invite window")
            if (System.currentTimeMillis() >= inv.expiresAtMs || inv.failures >= 5) {
                activeInvite = null
                _activeInvitePin.value = null
                _inviteExpiresAtMs.value = null
                return 403 to errJson("Invite window expired or locked")
            }
            val session = inv.sessions.remove(req.sessionId)
                ?: return 400 to errJson("Unknown or expired join session")
            val (macKey, aeadKey) = FerryCrypto.deriveJoinKeys(
                sharedSecret = session.shared,
                pin = inv.pin,
                salt = session.salt,
                serverCertFp = tlsIdentity.certFp,
                sessionId = req.sessionId
            )
            val expectedClientMac = FerryCrypto.macJoin(macKey, "client")
            if (!FerryCrypto.constantTimeEqualHex(expectedClientMac, req.clientMac)) {
                inv.failures += 1
                if (inv.failures >= 5) {
                    activeInvite = null
                    _activeInvitePin.value = null
                    _inviteExpiresAtMs.value = null
                    return 403 to errJson("Wrong PIN — invite locked")
                }
                return 403 to errJson("Wrong PIN")
            }
            val (nonceHex, ctHex) = FerryCrypto.encryptFleetKey(
                aeadKey = aeadKey,
                fleetKey = fleetKey,
                serverCertFp = tlsIdentity.certFp,
                sessionId = req.sessionId
            )
            val serverMac = FerryCrypto.macJoin(macKey, "server")
            200 to FerryJson.encodeToString(
                JoinFinishResponse(
                    nonce = nonceHex,
                    ciphertext = ctHex,
                    serverMac = serverMac,
                    fleetId = fleetKey.fleetId
                )
            )
        }
    }

    private fun writeClipboard(text: String): Boolean = runCatching {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        cm.setPrimaryClip(ClipData.newPlainText("Ferry", text))
        true
    }.getOrDefault(false)

    private fun guessMimeType(filename: String): String {
        val ext = filename.substringAfterLast('.', "").lowercase()
        if (ext.isEmpty()) return "application/octet-stream"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
    }
}
