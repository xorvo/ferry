package com.xorvo.ferry.core

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.descriptors.element
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Locale

object FerryConstants {
    const val PROTOCOL_VERSION = 2
    const val DEFAULT_PORT = 7337
    const val NSD_SERVICE_TYPE = "_ferry._tcp."
    const val MAX_TEXT_BYTES = 1024 * 1024
    const val MAX_JSON_BYTES = 1024 * 1024
    const val MAX_FOLDER_ITEMS = 5000
    const val GITHUB_RELEASES_API = "https://api.github.com/repos/xorvo/ferry/releases/latest"
}

val FerryJson = Json {
    ignoreUnknownKeys = true
    encodeDefaults = true
    explicitNulls = false
}

@Serializable
enum class FerryPolicy(val wireValue: String) {
    @SerialName("ask")
    ASK("ask"),

    @SerialName("fleet_only")
    FLEET_ONLY("fleet_only"),

    @SerialName("open")
    OPEN("open");

    val displayName: String
        get() = when (this) {
            ASK -> "Ask (Auto-accept Fleet)"
            FLEET_ONLY -> "Fleet Only"
            OPEN -> "Everyone on Network"
        }

    val shortName: String
        get() = when (this) {
            ASK -> "Ask"
            FLEET_ONLY -> "Fleet Only"
            OPEN -> "Open"
        }

    val summary: String
        get() = when (this) {
            ASK -> "Your Fleet devices send automatically. Other nearby devices prompt you to Accept or Accept & Trust."
            FLEET_ONLY -> "Only your Fleet devices can send to this phone. Other devices are ignored."
            OPEN -> "Any device on your LAN or Tailscale can send files without prompting."
        }
}

@Serializable
enum class OfferDecision(val wireValue: String) {
    @SerialName("accept")
    ACCEPT("accept"),

    @SerialName("accept_and_trust")
    ACCEPT_AND_TRUST("accept_and_trust"),

    @SerialName("decline")
    DECLINE("decline")
}

@Serializable
enum class FerryLifetime(val wireValue: String, val label: String, val chipLabel: String, val seconds: Long) {
    @SerialName("15m")
    QUARTER("15m", "For 15 minutes", "15m", 900L),

    @SerialName("1h")
    HOUR("1h", "For 1 hour", "1h", 3600L),

    @SerialName("24h")
    DAY("24h", "For 24 hours", "24h", 86400L);

    companion object {
        fun fromWire(value: String): FerryLifetime? = entries.firstOrNull { it.wireValue == value }
    }
}

@Serializable(with = FerryDestinationSerializer::class)
sealed class FerryDestination {
    data class Folder(val name: String) : FerryDestination()
    data class Temporary(val lifetime: FerryLifetime) : FerryDestination()

    val label: String
        get() = when (this) {
            is Folder -> name
            is Temporary -> lifetime.label
        }

    val chipLabel: String
        get() = when (this) {
            is Folder -> name
            is Temporary -> lifetime.chipLabel
        }

    val isTemporary: Boolean
        get() = this is Temporary

    companion object {
        val Inbox: FerryDestination = Folder("Inbox")
    }
}

object FerryDestinationSerializer : KSerializer<FerryDestination> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("FerryDestination") {
        element<String>("folder", isOptional = true)
        element<String>("temporary", isOptional = true)
    }

    override fun serialize(encoder: Encoder, value: FerryDestination) {
        val jsonEncoder = encoder as JsonEncoder
        val obj = buildJsonObject {
            when (value) {
                is FerryDestination.Folder -> put("folder", JsonPrimitive(value.name))
                is FerryDestination.Temporary -> put("temporary", JsonPrimitive(value.lifetime.wireValue))
            }
        }
        jsonEncoder.encodeJsonElement(obj)
    }

    override fun deserialize(decoder: Decoder): FerryDestination {
        val jsonDecoder = decoder as JsonDecoder
        val elem = jsonDecoder.decodeJsonElement()
        if (elem is JsonObject) {
            elem["folder"]?.jsonPrimitive?.content?.let { return FerryDestination.Folder(it) }
            elem["temporary"]?.jsonPrimitive?.content?.let {
                FerryLifetime.fromWire(it)?.let { lt -> return FerryDestination.Temporary(lt) }
            }
        }
        return FerryDestination.Inbox
    }
}

@Serializable
enum class OfferKind {
    @SerialName("files")
    FILES,

    @SerialName("folder")
    FOLDER,

    @SerialName("text")
    TEXT
}

@Serializable
data class InfoResponse(
    val version: Int,
    @SerialName("device_id") val deviceId: String,
    val name: String,
    val platform: String,
    @SerialName("cert_fp") val certFp: String,
    @SerialName("fleet_id") val fleetId: String? = null,
    @SerialName("fleet_name") val fleetName: String? = null,
    @SerialName("fleet_visible") val fleetVisible: Boolean = false,
    @SerialName("can_approve_joins") val canApproveJoins: Boolean = false,
    @SerialName("can_buffer") val canBuffer: Boolean = false,
    val ips: List<String> = emptyList(),
    val folders: List<String> = listOf("Inbox"),
    val temporary: Boolean = true,
    val policy: FerryPolicy = FerryPolicy.ASK,
    val inviting: Boolean = false,
    @SerialName("server_proof") val serverProof: String? = null
)

@Serializable
data class OfferItem(
    val path: String,
    val size: Long
)

@Serializable
data class OfferRequest(
    @SerialName("sender_name") val senderName: String,
    val destination: FerryDestination = FerryDestination.Inbox,
    val kind: OfferKind,
    @SerialName("root_name") val rootName: String? = null,
    @SerialName("empty_dirs") val emptyDirs: List<String> = emptyList(),
    val items: List<OfferItem> = emptyList(),
    val text: String? = null,
    val save: Boolean = false
)

@Serializable
data class OfferResponse(
    val status: String,
    @SerialName("transfer_id") val transferId: String? = null,
    @SerialName("upload_token") val uploadToken: String? = null,
    val clipboard: Boolean? = null,
    @SerialName("saved_as") val savedAs: String? = null,
    @SerialName("poll_after_ms") val pollAfterMs: Long? = null,
    @SerialName("status_token") val statusToken: String? = null
)

@Serializable
data class TransferStatusResponse(
    val status: String,
    @SerialName("upload_token") val uploadToken: String? = null,
    val clipboard: Boolean? = null,
    @SerialName("saved_as") val savedAs: String? = null,
    @SerialName("fleet_token") val fleetToken: String? = null
)

@Serializable
data class ItemUploadResponse(
    val index: Int,
    val size: Long,
    val sha256: String
)

@Serializable
data class CommitItem(
    val index: Int,
    val sha256: String
)

@Serializable
data class CommitRequest(
    val items: List<CommitItem>
)

@Serializable
data class SavedItem(
    val requested: String,
    @SerialName("saved_as") val savedAs: String,
    val size: Long,
    val sha256: String,
    val expires: Long? = null
)

@Serializable
data class CommitResponse(
    val status: String,
    val saved: List<SavedItem>
)

@Serializable
data class JoinStartRequest(
    @SerialName("device_id") val deviceId: String,
    val name: String,
    @SerialName("client_ephemeral_pub") val clientEphemeralPub: String
)

@Serializable
data class JoinStartResponse(
    @SerialName("session_id") val sessionId: String,
    @SerialName("server_ephemeral_pub") val serverEphemeralPub: String,
    val salt: String
)

@Serializable
data class JoinFinishRequest(
    @SerialName("session_id") val sessionId: String,
    @SerialName("client_mac") val clientMac: String
)

@Serializable
data class JoinFinishResponse(
    val nonce: String,
    val ciphertext: String,
    @SerialName("server_mac") val serverMac: String,
    @SerialName("fleet_id") val fleetId: String
)

@Serializable
data class ErrorResponse(
    val error: String
)

@Serializable
data class FleetPeerInfo(
    @SerialName("device_id") val deviceId: String,
    val name: String,
    val platform: String,
    val endpoints: List<String> = emptyList()
)

@Serializable
data class FleetBundle(
    @SerialName("fleet_key_hex") val fleetKeyHex: String,
    @SerialName("fleet_name") val fleetName: String,
    @SerialName("fleet_visible") val fleetVisible: Boolean = true,
    @SerialName("known_peers") val knownPeers: List<FleetPeerInfo> = emptyList()
)

@Serializable
data class FleetPeersResponse(
    @SerialName("fleet_name") val fleetName: String,
    @SerialName("fleet_visible") val fleetVisible: Boolean = true,
    val peers: List<FleetPeerInfo> = emptyList()
)

@Serializable
data class FleetPeersSyncRequest(
    val peers: List<FleetPeerInfo> = emptyList()
)

@Serializable
data class HubOfferRequest(
    @SerialName("target_device_id") val targetDeviceId: String,
    @SerialName("target_name") val targetName: String = "",
    @SerialName("sender_name") val senderName: String,
    val destination: FerryDestination = FerryDestination.Inbox,
    val kind: OfferKind,
    @SerialName("root_name") val rootName: String? = null,
    @SerialName("empty_dirs") val emptyDirs: List<String> = emptyList(),
    val items: List<OfferItem> = emptyList(),
    val text: String? = null,
    val save: Boolean = false
)

@Serializable
data class HubOfferResponse(
    val status: String,
    @SerialName("bundle_id") val bundleId: String,
    @SerialName("upload_token") val uploadToken: String? = null,
    @SerialName("expires_at") val expiresAt: Long = 0L
)

@Serializable
data class HubCommitResponse(
    val status: String,
    @SerialName("bundle_id") val bundleId: String,
    @SerialName("expires_at") val expiresAt: Long = 0L,
    val saved: List<SavedItem> = emptyList()
)

@Serializable
data class HubBundleItem(
    val index: Int,
    val path: String,
    val size: Long,
    val sha256: String
)

@Serializable
data class HubBundleSummary(
    @SerialName("bundle_id") val bundleId: String,
    @SerialName("target_device_id") val targetDeviceId: String,
    @SerialName("target_name") val targetName: String = "",
    @SerialName("sender_device_id") val senderDeviceId: String,
    @SerialName("sender_name") val senderName: String,
    val destination: FerryDestination = FerryDestination.Inbox,
    val kind: OfferKind,
    @SerialName("root_name") val rootName: String? = null,
    @SerialName("empty_dirs") val emptyDirs: List<String> = emptyList(),
    val items: List<HubBundleItem> = emptyList(),
    val text: String? = null,
    val save: Boolean = false,
    @SerialName("total_bytes") val totalBytes: Long = 0L,
    @SerialName("created_at") val createdAt: Long = 0L,
    @SerialName("expires_at") val expiresAt: Long = 0L
)

@Serializable
data class HubPendingResponse(
    @SerialName("hub_name") val hubName: String,
    val bundles: List<HubBundleSummary> = emptyList()
)

@Serializable
data class FleetJoinRequest(
    @SerialName("request_id") val requestId: String,
    @SerialName("device_id") val deviceId: String,
    val name: String,
    val platform: String,
    @SerialName("client_ephemeral_pub") val clientEphemeralPub: String
)

@Serializable
data class FleetJoinRequestResponse(
    val status: String,
    @SerialName("request_id") val requestId: String,
    @SerialName("status_token") val statusToken: String,
    @SerialName("safety_code") val safetyCode: String,
    @SerialName("poll_after_ms") val pollAfterMs: Long = 500L
)

@Serializable
data class FleetJoinStatusResponse(
    val status: String,
    @SerialName("server_ephemeral_pub") val serverEphemeralPub: String? = null,
    val salt: String? = null,
    val nonce: String? = null,
    val ciphertext: String? = null
)

data class PendingJoinRequestUi(
    val requestId: String,
    val deviceId: String,
    val name: String,
    val platform: String,
    val safetyCode: String,
    val createdAtMs: Long = System.currentTimeMillis()
)

data class DiscoveredFleet(
    val fleetId: String,
    val fleetName: String,
    val peers: List<FerryPeer>
) {
    val approvers: List<FerryPeer>
        get() = peers.filter { it.online && it.canApproveJoins }

    val viaSummary: String
        get() = peers.filter { it.online }.map { it.via.label }.distinct().joinToString(" & ")
}

enum class ReachVia(val priority: Int, val label: String) {
    LAN(0, "LAN"),
    TAILSCALE(1, "Tailscale"),
    CACHED(2, "Saved")
}

enum class PeerAccessState(val label: String) {
    TRUSTED("Auto-accept"),
    ASK_REQUIRED("Asks to accept"),
    OPEN("Open"),
    LOCKED("Fleet only")
}

data class FerryPeer(
    val deviceId: String,
    val name: String,
    val platform: String,
    val host: String,
    val port: Int,
    val via: ReachVia,
    val fleetVerified: Boolean,
    val fleetId: String? = null,
    val fleetName: String? = null,
    val fleetVisible: Boolean = false,
    val canApproveJoins: Boolean = false,
    val canBuffer: Boolean = false,
    val ips: List<String> = emptyList(),
    val policy: FerryPolicy,
    val inviting: Boolean,
    val online: Boolean,
    val folders: List<String>,
    val temporary: Boolean,
    val useWifiSocketFactory: Boolean = false
) {
    val accessState: PeerAccessState
        get() = when {
            fleetVerified -> PeerAccessState.TRUSTED
            policy == FerryPolicy.ASK -> PeerAccessState.ASK_REQUIRED
            policy == FerryPolicy.OPEN -> PeerAccessState.OPEN
            else -> PeerAccessState.LOCKED
        }

    val canSend: Boolean
        get() = online && accessState != PeerAccessState.LOCKED

    val options: List<FerryDestination>
        get() {
            val list = mutableListOf<FerryDestination>()
            list.addAll(folders.ifEmpty { listOf("Inbox") }.map { FerryDestination.Folder(it) })
            if (temporary) {
                list.addAll(FerryLifetime.entries.map { FerryDestination.Temporary(it) })
            }
            return list
        }
}

@Serializable
data class CachedPeer(
    val deviceId: String,
    val name: String,
    val platform: String,
    val endpoints: List<String>,
    val lastSeen: Long,
    val folders: List<String> = listOf("Inbox"),
    val temporary: Boolean = true
)

data class PendingIncomingOffer(
    val id: String,
    val senderName: String,
    val senderDeviceId: String,
    val kind: OfferKind,
    val summary: String,
    val destinationLabel: String,
    val totalBytes: Long,
    val createdAtMs: Long = System.currentTimeMillis()
)

data class TransferProgress(
    val currentFile: String,
    val bytesSent: Long,
    val totalBytes: Long,
    val bytesPerSecond: Double = 0.0,
    val itemIndex: Int = 0,
    val totalItems: Int = 1
) {
    val fraction: Float
        get() = if (totalBytes <= 0L) 1f else (bytesSent.toDouble() / totalBytes.toDouble()).toFloat().coerceIn(0f, 1f)

    val speedText: String?
        get() = if (bytesPerSecond > 1024.0) "${FerryValidation.humanBytes(bytesPerSecond.toLong())}/s" else null

    val etaText: String?
        get() {
            if (bytesPerSecond <= 1024.0 || bytesSent >= totalBytes) return null
            val rem = (totalBytes - bytesSent) / bytesPerSecond
            return when {
                rem < 1.0 -> "<1s left"
                rem < 60.0 -> "${rem.toInt()}s left"
                else -> "${(rem / 60).toInt()}m ${(rem % 60).toInt()}s left"
            }
        }
}

data class IncomingProgress(
    val senderName: String,
    val currentFile: String,
    val bytesReceived: Long,
    val totalBytes: Long,
    val bytesPerSecond: Double = 0.0,
    val itemIndex: Int = 0,
    val totalItems: Int = 1
) {
    val fraction: Float
        get() = if (totalBytes <= 0L) 1f else (bytesReceived.toDouble() / totalBytes.toDouble()).toFloat().coerceIn(0f, 1f)

    val speedText: String?
        get() = if (bytesPerSecond > 1024.0) "${FerryValidation.humanBytes(bytesPerSecond.toLong())}/s" else null
}

@Serializable
data class ReceivedRecord(
    val id: String,
    val timestampEpochSec: Long,
    val senderName: String,
    val kind: String, // "file" | "folder" | "text"
    val title: String,
    val contentUri: String? = null,
    val localPath: String? = null,
    val mimeType: String? = null,
    val textContent: String? = null,
    val size: Long,
    val isTemporary: Boolean = false,
    val expiresAtEpochSec: Long? = null
) {
    val detectedUrl: String?
        get() {
            val t = textContent?.trim() ?: return null
            if (t.isEmpty() || t.contains('\n')) return null
            return if (t.startsWith("http://", ignoreCase = true) || t.startsWith("https://", ignoreCase = true)) {
                t
            } else {
                null
            }
        }

    fun remainingExpiryLabel(nowEpochSec: Long = System.currentTimeMillis() / 1000L): String? {
        if (!isTemporary) return null
        val exp = expiresAtEpochSec ?: return null
        val rem = exp - nowEpochSec
        return when {
            rem <= 0 -> "Expiring…"
            rem < 60 -> "${rem}s left"
            rem < 3600 -> "${rem / 60}m left"
            else -> {
                val h = rem / 3600
                val m = (rem % 3600) / 60
                if (m > 0) "${h}h ${m}m left" else "${h}h left"
            }
        }
    }
}

object FerryValidation {
    fun isValidFilename(name: String): Boolean {
        if (name.isEmpty() || name.toByteArray(Charsets.UTF_8).size > 255 || name.startsWith(".")) return false
        if (name.contains('/') || name.contains('\\')) return false
        for (ch in name) {
            val code = ch.code
            if (Character.isISOControl(ch)) return false
            if (code in 0x202A..0x202E || code in 0x2066..0x2069) return false
        }
        return true
    }

    fun isValidRelPath(rel: String): Boolean {
        if (rel.isEmpty() || rel.startsWith("/") || rel.endsWith("/") || rel.contains('\\')) return false
        val segs = rel.split('/')
        if (segs.size > 64) return false
        for (seg in segs) {
            if (seg.isEmpty() || seg.toByteArray(Charsets.UTF_8).size > 255 || seg == "." || seg == "..") {
                return false
            }
            for (ch in seg) {
                val code = ch.code
                if (Character.isISOControl(ch)) return false
                if (code in 0x202A..0x202E || code in 0x2066..0x2069) return false
            }
        }
        return true
    }

    fun sanitizeFilename(raw: String, fallback: String = "file.bin"): String {
        val cleaned = raw.trim().replace('/', '_').replace('\\', '_').trimStart('.')
        return if (cleaned.isNotEmpty() && isValidFilename(cleaned)) cleaned else fallback
    }

    fun dedupName(name: String, attempt: Int): String {
        if (attempt <= 0) return name
        val suffix = " (${attempt + 1})"
        val dot = name.lastIndexOf('.')
        return if (dot > 0) {
            "${name.substring(0, dot)}$suffix.${name.substring(dot + 1)}"
        } else {
            "$name$suffix"
        }
    }

    fun isTailscaleIp(host: String): Boolean {
        val parts = host.split('.').mapNotNull { it.toIntOrNull() }
        if (parts.size != 4) return false
        return parts[0] == 100 && parts[1] in 64..127
    }

    fun isPrivateLanIp(host: String): Boolean {
        val parts = host.split('.').mapNotNull { it.toIntOrNull() }
        if (parts.size != 4) return false
        return when {
            parts[0] == 10 -> true
            parts[0] == 172 && parts[1] in 16..31 -> true
            parts[0] == 192 && parts[1] == 168 -> true
            else -> false
        }
    }

    fun humanBytes(n: Long): String {
        val f = n.coerceAtLeast(0L).toDouble()
        return when {
            f >= 1_073_741_824.0 -> String.format(Locale.US, "%.2f GiB", f / 1_073_741_824.0)
            f >= 1_048_576.0 -> String.format(Locale.US, "%.1f MiB", f / 1_048_576.0)
            f >= 1024.0 -> String.format(Locale.US, "%.1f KiB", f / 1024.0)
            else -> "$n B"
        }
    }
}
