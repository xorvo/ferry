package com.xorvo.ferry.core

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

@Serializable
data class FerryPersistedState(
    val deviceId: String,
    val ed25519SeedHex: String,
    val deviceName: String,
    val port: Int = FerryConstants.DEFAULT_PORT,
    val policy: FerryPolicy = FerryPolicy.ASK,
    val fleetKeyHex: String? = null,
    val fleetName: String? = null,
    val fleetVisible: Boolean = true,
    val canApproveJoins: Boolean = true,
    val blockedDevices: Set<String> = emptySet(),
    val cachedPeers: Map<String, CachedPeer> = emptyMap(),
    val manualHosts: List<String> = emptyList(),
    val received: List<ReceivedRecord> = emptyList(),
    val lastPeerId: String? = null,
    val preferredDestinations: Map<String, FerryDestination> = emptyMap()
)

class FerryStore(private val context: Context) {
    private val lock = Any()
    private val stateFile = File(context.filesDir, "ferry-state-v2.json")
    private val _state: MutableStateFlow<FerryPersistedState>
    val state: StateFlow<FerryPersistedState>

    val tempDirectory: File
        get() = File(context.filesDir, "Temporary").apply { mkdirs() }

    val inboxFallbackDirectory: File
        get() = File(context.filesDir, "Inbox").apply { mkdirs() }

    init {
        val initial = loadOrCreate()
        _state = MutableStateFlow(initial)
        state = _state.asStateFlow()
    }

    private fun loadOrCreate(): FerryPersistedState {
        if (stateFile.exists()) {
            try {
                return FerryJson.decodeFromString<FerryPersistedState>(stateFile.readText())
            } catch (_: Exception) {
                // Fall through and recreate
            }
        }
        val (deviceId, seedHex) = FerryCrypto.generateEd25519Identity()
        val rawName = Build.MODEL?.takeIf { it.isNotBlank() } ?: "Android"
        val cleanName = cleanDeviceName(rawName)
        val created = FerryPersistedState(
            deviceId = deviceId,
            ed25519SeedHex = seedHex,
            deviceName = cleanName
        )
        saveUnlocked(created)
        return created
    }

    val current: FerryPersistedState get() = _state.value
    val deviceId: String get() = current.deviceId
    val deviceName: String get() = current.deviceName
    val port: Int get() = current.port
    val policy: FerryPolicy get() = current.policy

    val fleetKey: FleetKey?
        get() = current.fleetKeyHex?.let { runCatching { FleetKey.fromHex(it) }.getOrNull() }

    val effectiveFleetName: String
        get() = current.fleetName?.trim()?.takeIf { it.isNotEmpty() } ?: "My Fleet"

    val fleetVisible: Boolean get() = current.fleetVisible
    val canApproveJoins: Boolean get() = current.canApproveJoins

    fun setFleetKey(key: FleetKey?) = mutate {
        if (key == null) it.copy(fleetKeyHex = null, fleetName = null)
        else it.copy(fleetKeyHex = key.hex)
    }

    fun createFleet(name: String, visible: Boolean = true): FleetKey {
        val key = fleetKey ?: FleetKey.generate()
        val cleanName = cleanDeviceName(name).ifEmpty { "My Fleet" }
        mutate {
            it.copy(
                fleetKeyHex = key.hex,
                fleetName = cleanName,
                fleetVisible = visible,
                canApproveJoins = true
            )
        }
        return key
    }

    fun setFleetName(name: String) {
        val clean = cleanDeviceName(name)
        if (clean.isNotEmpty()) mutate { it.copy(fleetName = clean) }
    }

    fun setFleetVisible(visible: Boolean) = mutate { it.copy(fleetVisible = visible) }

    fun setCanApproveJoins(can: Boolean) = mutate { it.copy(canApproveJoins = can) }

    fun adoptFleetBundle(bundle: FleetBundle) {
        val fk = FleetKey.fromHex(bundle.fleetKeyHex)
        val now = System.currentTimeMillis() / 1000L
        mutate { st ->
            var peers = st.cachedPeers
            for (p in bundle.knownPeers) {
                if (p.deviceId == st.deviceId || p.endpoints.isEmpty()) continue
                val existing = peers[p.deviceId]
                val mergedEps = (p.endpoints + existing?.endpoints.orEmpty()).distinct().take(8)
                peers = peers + (
                    p.deviceId to CachedPeer(
                        deviceId = p.deviceId,
                        name = p.name,
                        platform = p.platform,
                        endpoints = mergedEps,
                        lastSeen = now,
                        folders = existing?.folders ?: listOf("Inbox"),
                        temporary = existing?.temporary ?: true
                    )
                )
            }
            st.copy(
                fleetKeyHex = fk.hex,
                fleetName = bundle.fleetName.trim().ifEmpty { st.fleetName ?: "My Fleet" },
                fleetVisible = bundle.fleetVisible,
                cachedPeers = peers
            )
        }
    }

    fun mergeFleetPeers(resp: FleetPeersResponse, authoritativeDeviceId: String? = null) {
        val now = System.currentTimeMillis() / 1000L
        mutate { st ->
            var peers = st.cachedPeers
            for (p in resp.peers) {
                if (p.deviceId == st.deviceId || p.endpoints.isEmpty()) continue
                val existing = peers[p.deviceId]
                val isAuthoritative = authoritativeDeviceId != null && p.deviceId == authoritativeDeviceId
                val rawEps = if (isAuthoritative) p.endpoints else (p.endpoints + existing?.endpoints.orEmpty())
                val mergedEps = rawEps
                    .filter { ep ->
                        val host = ep.substringBeforeLast(':')
                        FerryDiscovery.isRoutablePeerHost(host)
                    }
                    .distinct()
                    .sortedWith(compareBy({ FerryValidation.isTailscaleIp(it.substringBeforeLast(':')) }, { it }))
                    .take(8)
                if (mergedEps.isEmpty()) continue
                peers = peers + (
                    p.deviceId to CachedPeer(
                        deviceId = p.deviceId,
                        name = p.name,
                        platform = p.platform,
                        endpoints = mergedEps,
                        lastSeen = now,
                        folders = existing?.folders ?: listOf("Inbox"),
                        temporary = existing?.temporary ?: true
                    )
                )
            }
            st.copy(
                fleetName = st.fleetName?.takeIf { it.isNotBlank() } ?: resp.fleetName,
                cachedPeers = peers
            )
        }
    }

    fun ensureFleetKey(): FleetKey {
        fleetKey?.let { return it }
        val created = FleetKey.generate()
        setFleetKey(created)
        return created
    }

    fun setDeviceName(name: String) {
        val clean = cleanDeviceName(name)
        if (clean.isNotEmpty()) mutate { it.copy(deviceName = clean) }
    }

    fun setPolicy(policy: FerryPolicy) = mutate { it.copy(policy = policy) }

    fun setLastPeerId(id: String?) = mutate { it.copy(lastPeerId = id) }

    fun preferredDestination(deviceId: String): FerryDestination =
        current.preferredDestinations[deviceId] ?: FerryDestination.Inbox

    fun setPreferredDestination(dest: FerryDestination, deviceId: String) = mutate { st ->
        st.copy(preferredDestinations = st.preferredDestinations + (deviceId to dest))
    }

    fun addManualHost(raw: String) {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return
        val normalized = if (trimmed.contains(':')) trimmed else "$trimmed:${FerryConstants.DEFAULT_PORT}"
        mutate { st ->
            if (st.manualHosts.contains(normalized)) st
            else st.copy(manualHosts = st.manualHosts + normalized)
        }
    }

    fun removeManualHost(host: String) = mutate { st ->
        st.copy(manualHosts = st.manualHosts.filterNot { it == host })
    }

    fun upsertCachedPeer(
        deviceId: String,
        name: String,
        platform: String,
        endpoint: String,
        folders: List<String>,
        temporary: Boolean
    ) {
        val now = System.currentTimeMillis() / 1000L
        mutate { st ->
            val existing = st.cachedPeers[deviceId]
            val endpoints = if (existing != null) {
                (listOf(endpoint) + existing.endpoints.filterNot { it == endpoint }).take(6)
            } else {
                listOf(endpoint)
            }
            val updated = CachedPeer(
                deviceId = deviceId,
                name = name,
                platform = platform,
                endpoints = endpoints,
                lastSeen = now,
                folders = folders.ifEmpty { listOf("Inbox") },
                temporary = temporary
            )
            st.copy(cachedPeers = st.cachedPeers + (deviceId to updated))
        }
    }

    fun addReceived(record: ReceivedRecord) = mutate { st ->
        st.copy(received = (listOf(record) + st.received).take(100))
    }

    fun removeReceived(id: String) = mutate { st ->
        val rec = st.received.firstOrNull { it.id == id }
        if (rec?.localPath != null) {
            runCatching { File(rec.localPath).deleteRecursively() }
        }
        st.copy(received = st.received.filterNot { it.id == id })
    }

    /**
     * Publishes a staged file into public Downloads/Ferry (Android 10+ MediaStore) so it appears
     * right in the user's Files / Downloads app, returning (savedDisplayName, contentUriString, localPath).
     */
    fun publishToDownloads(
        stagedFile: File,
        requestedName: String,
        mimeType: String
    ): Triple<String, String?, String?> {
        val cleanName = FerryValidation.sanitizeFilename(requestedName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, cleanName)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Ferry")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            if (uri != null) {
                try {
                    resolver.openOutputStream(uri)?.use { out ->
                        FileInputStream(stagedFile).use { inp ->
                            inp.copyTo(out, bufferSize = 256 * 1024)
                        }
                    }
                    values.clear()
                    values.put(MediaStore.Downloads.IS_PENDING, 0)
                    resolver.update(uri, values, null, null)
                    stagedFile.delete()
                    val finalName = queryDisplayName(uri) ?: cleanName
                    return Triple(finalName, uri.toString(), null)
                } catch (_: Exception) {
                    runCatching { resolver.delete(uri, null, null) }
                }
            }
        }

        // Fallback for API 26-28 or if MediaStore insert fails
        val dir = inboxFallbackDirectory
        var finalName = cleanName
        var dest = File(dir, finalName)
        for (attempt in 0 until 10_000) {
            val cand = FerryValidation.dedupName(cleanName, attempt)
            val f = File(dir, cand)
            if (!f.exists()) {
                finalName = cand
                dest = f
                break
            }
        }
        if (!stagedFile.renameTo(dest)) {
            FileInputStream(stagedFile).use { inp ->
                FileOutputStream(dest).use { out -> inp.copyTo(out, 256 * 1024) }
            }
            stagedFile.delete()
        }
        return Triple(finalName, null, dest.absolutePath)
    }

    fun keepTemporaryRecord(id: String): Boolean {
        val rec = current.received.firstOrNull { it.id == id } ?: return false
        if (!rec.isTemporary) return false
        val path = rec.localPath ?: return false
        val src = File(path)
        if (!src.exists() || src.isDirectory) return false

        val mime = rec.mimeType ?: "application/octet-stream"
        val (savedName, uriStr, newLocalPath) = publishToDownloads(src, rec.title, mime)
        mutate { st ->
            st.copy(
                received = st.received.map {
                    if (it.id == id) {
                        it.copy(
                            title = savedName,
                            contentUri = uriStr,
                            localPath = newLocalPath,
                            isTemporary = false,
                            expiresAtEpochSec = null
                        )
                    } else it
                }
            )
        }
        return true
    }

    fun sweepExpiredTemporary() {
        val now = System.currentTimeMillis() / 1000L
        val expired = current.received.filter {
            it.isTemporary && (it.expiresAtEpochSec ?: Long.MAX_VALUE) <= now
        }
        if (expired.isEmpty()) return
        for (rec in expired) {
            rec.localPath?.let { runCatching { File(it).deleteRecursively() } }
        }
        val expiredIds = expired.map { it.id }.toSet()
        mutate { st ->
            st.copy(received = st.received.filterNot { it.id in expiredIds })
        }
    }

    private fun queryDisplayName(uri: android.net.Uri): String? {
        return try {
            context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun mutate(transform: (FerryPersistedState) -> FerryPersistedState) {
        synchronized(lock) {
            val next = transform(_state.value)
            _state.value = next
            saveUnlocked(next)
        }
    }

    private fun saveUnlocked(state: FerryPersistedState) {
        val tmp = File(context.filesDir, "ferry-state-v2.json.tmp")
        tmp.writeText(FerryJson.encodeToString(state))
        tmp.renameTo(stateFile)
    }

    companion object {
        fun cleanDeviceName(raw: String): String =
            raw.trim().filterNot { Character.isISOControl(it) }.take(32).ifEmpty { "Android" }
    }
}
