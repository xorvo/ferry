package com.xorvo.ferry.ui

import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.Inbox
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.Pin
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Schedule
import androidx.compose.material.icons.rounded.TextFields
import androidx.compose.material.icons.rounded.WifiFind
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.xorvo.ferry.FerryApp
import com.xorvo.ferry.core.DiscoveredFleet
import com.xorvo.ferry.core.FerryClient
import com.xorvo.ferry.core.FerryClientException
import com.xorvo.ferry.core.FerryDestination
import com.xorvo.ferry.core.FerryPeer
import com.xorvo.ferry.core.FerryUploadItem
import com.xorvo.ferry.core.FerryValidation
import com.xorvo.ferry.core.FleetKey
import com.xorvo.ferry.core.PeerAccessState
import com.xorvo.ferry.core.ReachVia
import com.xorvo.ferry.core.TransferProgress
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SendTab(
    app: FerryApp,
    onToast: (FerryToast) -> Unit,
    onOpenPairQr: () -> Unit,
    onOpenPairPin: (FerryPeer?) -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val state by app.store.state.collectAsState()
    val peers by app.discovery.peers.collectAsState()
    val nearbyFleets by app.discovery.nearbyFleets.collectAsState()
    val isScanning by app.discovery.isScanning.collectAsState()

    val myDevices = remember(peers) { peers.filter { it.fleetVerified } }
    val nearbyPeers = remember(peers) { peers.filter { !it.fleetVerified && it.online } }
    val selectablePeers = remember(peers) {
        peers.filter { p -> p.online || (p.fleetVerified && app.discovery.bestHub(p.deviceId) != null) }
    }
    val hasFleet = state.fleetKeyHex != null

    var joiningFleet by remember { mutableStateOf<DiscoveredFleet?>(null) }
    var showCreateFleet by remember { mutableStateOf(false) }

    var selectedPeerId by remember { mutableStateOf<String?>(null) }
    val selectedPeer = remember(selectedPeerId, state.lastPeerId, selectablePeers) {
        selectedPeerId?.let { id -> selectablePeers.firstOrNull { it.deviceId == id } }
            ?: state.lastPeerId?.let { id -> selectablePeers.firstOrNull { it.deviceId == id } }
            ?: selectablePeers.firstOrNull { it.online && it.canSend }
            ?: selectablePeers.firstOrNull { it.online }
            ?: selectablePeers.firstOrNull()
    }

    fun hubFor(peer: FerryPeer): FerryPeer? =
        if (peer.fleetVerified) app.discovery.bestHub(peer.deviceId) else null

    var destination by remember { mutableStateOf<FerryDestination>(FerryDestination.Inbox) }
    LaunchedEffect(selectedPeer?.deviceId) {
        val peer = selectedPeer ?: return@LaunchedEffect
        val pref = app.store.preferredDestination(peer.deviceId)
        destination = if (peer.options.contains(pref)) pref else FerryDestination.Inbox
    }

    var showAddHost by remember { mutableStateOf(false) }
    var showTextSheet by remember { mutableStateOf(false) }
    var isSending by remember { mutableStateOf(false) }
    var activeClient by remember { mutableStateOf<FerryClient?>(null) }
    var activeJob by remember { mutableStateOf<Job?>(null) }
    var waitingApprovalOn by remember { mutableStateOf<String?>(null) }
    var progress by remember { mutableStateOf<TransferProgress?>(null) }
    var activeHubName by remember { mutableStateOf<String?>(null) }

    fun cancelActive() {
        activeClient?.cancel()
        activeJob?.cancel()
        activeClient = null
        waitingApprovalOn = null
        progress = null
        activeHubName = null
        isSending = false
    }

    fun shouldFailoverToHub(e: Throwable): Boolean {
        if (e is FerryClientException) {
            return when (e.code) {
                FerryClientException.Kind.CANCELLED,
                FerryClientException.Kind.DECLINED,
                FerryClientException.Kind.PAIRING_REQUIRED,
                FerryClientException.Kind.HASH_MISMATCH,
                FerryClientException.Kind.APPROVAL_TIMED_OUT -> false
                else -> true
            }
        }
        return e !is kotlinx.coroutines.CancellationException
    }

    fun adoptFleetIfPresent(token: String?): Boolean {
        if (token == null) return false
        val fk = runCatching { FleetKey.fromToken(token) }.getOrNull() ?: return false
        app.store.setFleetKey(fk)
        app.refreshAdvertisement()
        app.discovery.refresh()
        return true
    }

    fun sendTextTo(peer: FerryPeer, text: String, saveAsFile: Boolean) {
        activeJob?.cancel()
        activeJob = scope.launch {
            val fallbackHub = hubFor(peer)
            isSending = true
            waitingApprovalOn = null
            activeHubName = if (peer.online) null else fallbackHub?.name
            try {
                if (!peer.online) {
                    val hub = fallbackHub ?: run {
                        onToast(FerryToast(FerryToast.Kind.ERROR, "${peer.name} is offline and no Fleet Hub is online"))
                        return@launch
                    }
                    val hubClient = FerryClient(
                        hub.host,
                        hub.port,
                        app.store.deviceId,
                        app.store.fleetKey,
                        15L,
                        if (hub.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, hub.host) else null
                    )
                    activeClient = hubClient
                    hubClient.sendTextViaHub(peer.deviceId, peer.name, app.store.deviceName, text, destination, saveAsFile)
                    onToast(FerryToast(FerryToast.Kind.SUCCESS, "Queued text on ${hub.name} for ${peer.name}"))
                    return@launch
                }

                val client = FerryClient(
                    peer.host,
                    peer.port,
                    app.store.deviceId,
                    app.store.fleetKey,
                    15L,
                    if (peer.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, peer.host) else null
                )
                activeClient = client
                val res = client.sendText(
                    senderName = app.store.deviceName,
                    text = text,
                    destination = destination,
                    save = saveAsFile,
                    onWaitingForApproval = { waitingApprovalOn = peer.name }
                )
                val paired = adoptFleetIfPresent(res.receivedFleetToken)
                val base = when {
                    res.clipboard && res.savedAs != null -> "Copied & saved on ${peer.name}"
                    res.clipboard -> "Copied to ${peer.name} clipboard"
                    res.savedAs != null -> "Saved to ${peer.name} as ${res.savedAs}"
                    else -> "Sent text to ${peer.name}"
                }
                onToast(FerryToast(FerryToast.Kind.SUCCESS, if (paired) "$base · Joined Fleet!" else base))
            } catch (e: Throwable) {
                if (shouldFailoverToHub(e) && fallbackHub != null) {
                    activeHubName = fallbackHub.name
                    waitingApprovalOn = null
                    runCatching {
                        val hubClient = FerryClient(
                            fallbackHub.host,
                            fallbackHub.port,
                            app.store.deviceId,
                            app.store.fleetKey,
                            15L,
                            if (fallbackHub.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, fallbackHub.host) else null
                        )
                        activeClient = hubClient
                        hubClient.sendTextViaHub(peer.deviceId, peer.name, app.store.deviceName, text, destination, saveAsFile)
                    }.onSuccess {
                        onToast(FerryToast(FerryToast.Kind.SUCCESS, "${peer.name} went offline — queued text on ${fallbackHub.name}"))
                        return@launch
                    }.onFailure { hubErr ->
                        onToast(FerryToast(FerryToast.Kind.ERROR, hubErr.message ?: "Hub buffer failed"))
                        return@launch
                    }
                }
                when (e) {
                    is FerryClientException -> when (e.code) {
                        FerryClientException.Kind.CANCELLED ->
                            onToast(FerryToast(FerryToast.Kind.INFO, "Transfer cancelled"))
                        FerryClientException.Kind.PAIRING_REQUIRED ->
                            onToast(FerryToast(FerryToast.Kind.ERROR, e.message, "Join Fleet", onOpenPairQr))
                        else ->
                            onToast(FerryToast(FerryToast.Kind.ERROR, e.message))
                    }
                    else -> onToast(FerryToast(FerryToast.Kind.ERROR, e.message ?: "Send failed"))
                }
            } finally {
                activeClient = null
                isSending = false
                waitingApprovalOn = null
                activeHubName = null
            }
        }
    }

    suspend fun executeFileItemsSend(peer: FerryPeer, items: List<FerryUploadItem>) {
        val fallbackHub = hubFor(peer)
        val totalBytes = items.sumOf { it.size }.coerceAtLeast(1L)
        activeHubName = if (peer.online) null else fallbackHub?.name

        if (!peer.online) {
            val hub = fallbackHub ?: run {
                onToast(FerryToast(FerryToast.Kind.ERROR, "${peer.name} is offline and no Fleet Hub is online"))
                return
            }
            val hubClient = FerryClient(
                hub.host,
                hub.port,
                app.store.deviceId,
                app.store.fleetKey,
                120L,
                if (hub.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, hub.host) else null
            )
            activeClient = hubClient
            val res = hubClient.sendFilesViaHub(
                targetDeviceId = peer.deviceId,
                targetName = peer.name,
                senderName = app.store.deviceName,
                files = items,
                destination = destination,
                onProgress = { prog -> progress = prog }
            )
            val label = if (res.saved.size == 1) res.saved[0].savedAs else "${res.saved.size} files"
            onToast(FerryToast(FerryToast.Kind.SUCCESS, "Queued $label on ${hub.name} for ${peer.name}"))
            return
        }

        val client = FerryClient(
            peer.host,
            peer.port,
            app.store.deviceId,
            app.store.fleetKey,
            120L,
            if (peer.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, peer.host) else null
        )
        activeClient = client
        try {
            val res = client.sendFiles(
                senderName = app.store.deviceName,
                files = items,
                destination = destination,
                onWaitingForApproval = { waitingApprovalOn = peer.name },
                onProgress = { prog ->
                    waitingApprovalOn = null
                    progress = prog
                }
            )
            val paired = adoptFleetIfPresent(res.receivedFleetToken)
            val base = if (res.saved.size == 1) {
                "Sent ${res.saved[0].savedAs} → ${peer.name}"
            } else {
                "Sent ${res.saved.size} files → ${peer.name}"
            }
            onToast(FerryToast(FerryToast.Kind.SUCCESS, if (paired) "$base · Joined Fleet!" else base))
        } catch (e: Throwable) {
            if (shouldFailoverToHub(e) && fallbackHub != null) {
                activeHubName = fallbackHub.name
                waitingApprovalOn = null
                progress = TransferProgress("Switching to hub ${fallbackHub.name}…", 0L, totalBytes, 0.0, 0, items.size)
                val hubClient = FerryClient(
                    fallbackHub.host,
                    fallbackHub.port,
                    app.store.deviceId,
                    app.store.fleetKey,
                    120L,
                    if (fallbackHub.useWifiSocketFactory) FerryClient.socketFactoryForHost(context, fallbackHub.host) else null
                )
                activeClient = hubClient
                val res = hubClient.sendFilesViaHub(
                    targetDeviceId = peer.deviceId,
                    targetName = peer.name,
                    senderName = app.store.deviceName,
                    files = items,
                    destination = destination,
                    onProgress = { prog -> progress = prog }
                )
                val label = if (res.saved.size == 1) res.saved[0].savedAs else "${res.saved.size} files"
                onToast(FerryToast(FerryToast.Kind.SUCCESS, "${peer.name} went offline — buffered $label on ${fallbackHub.name}"))
            } else {
                throw e
            }
        }
    }

    fun sendClipboardUrisTo(peer: FerryPeer, uris: List<Uri>) {
        if (uris.isEmpty()) return
        activeJob?.cancel()
        activeJob = scope.launch {
            isSending = true
            waitingApprovalOn = null
            progress = TransferProgress("Staging clipboard…", 0L, 1L, 0.0, 0, uris.size)
            val stagedFiles = mutableListOf<File>()
            try {
                val items = uris.mapIndexed { idx, uri ->
                    stageClipboardUri(context, uri, idx, stagedFiles)
                }
                executeFileItemsSend(peer, items)
            } catch (e: FerryClientException) {
                when (e.code) {
                    FerryClientException.Kind.CANCELLED ->
                        onToast(FerryToast(FerryToast.Kind.INFO, "Transfer cancelled"))
                    FerryClientException.Kind.PAIRING_REQUIRED ->
                        onToast(FerryToast(FerryToast.Kind.ERROR, e.message, "Join Fleet", onOpenPairQr))
                    else ->
                        onToast(FerryToast(FerryToast.Kind.ERROR, e.message))
                }
            } catch (e: Exception) {
                onToast(FerryToast(FerryToast.Kind.ERROR, e.message ?: "Could not read clipboard image"))
            } finally {
                stagedFiles.forEach { runCatching { it.delete() } }
                activeClient = null
                isSending = false
                progress = null
                waitingApprovalOn = null
                activeHubName = null
            }
        }
    }

    fun sendUrisTo(peer: FerryPeer, uris: List<Uri>) {
        if (uris.isEmpty()) return
        activeJob?.cancel()
        activeJob = scope.launch {
            isSending = true
            waitingApprovalOn = null
            progress = TransferProgress("Preparing files…", 0L, 1L, 0.0, 0, uris.size)
            try {
                val items = uris.mapIndexed { idx, uri ->
                    buildUploadItemFromUri(context, uri, idx)
                }
                executeFileItemsSend(peer, items)
            } catch (e: FerryClientException) {
                when (e.code) {
                    FerryClientException.Kind.CANCELLED ->
                        onToast(FerryToast(FerryToast.Kind.INFO, "Transfer cancelled"))
                    FerryClientException.Kind.PAIRING_REQUIRED ->
                        onToast(FerryToast(FerryToast.Kind.ERROR, e.message, "Join Fleet", onOpenPairQr))
                    else ->
                        onToast(FerryToast(FerryToast.Kind.ERROR, e.message))
                }
            } catch (e: Exception) {
                onToast(FerryToast(FerryToast.Kind.ERROR, e.message ?: "Send failed"))
            } finally {
                activeClient = null
                isSending = false
                progress = null
                waitingApprovalOn = null
                activeHubName = null
            }
        }
    }

    val mediaPicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.PickMultipleVisualMedia()
    ) { uris ->
        val peer = selectedPeer ?: return@rememberLauncherForActivityResult
        if (uris.isNotEmpty()) sendUrisTo(peer, uris)
    }

    val filePicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        val peer = selectedPeer ?: return@rememberLauncherForActivityResult
        if (uris.isNotEmpty()) sendUrisTo(peer, uris)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(FerryColors.Canvas)
    ) {
        TopAppBar(
            title = { Text("Ferry", fontWeight = FontWeight.Bold, fontSize = 26.sp, color = FerryColors.Ink) },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = FerryColors.Canvas),
            actions = {
                IconButton(onClick = { showAddHost = true }) {
                    Icon(Icons.Rounded.Add, contentDescription = "Add Host", tint = FerryColors.Lime)
                }
                IconButton(onClick = { app.discovery.refresh() }) {
                    if (isScanning) {
                        CircularProgressIndicator(
                            color = FerryColors.Lime,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(18.dp)
                        )
                    } else {
                        Icon(Icons.Rounded.Refresh, contentDescription = "Refresh", tint = FerryColors.Lime)
                    }
                }
            }
        )

        LazyColumn(
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
            modifier = Modifier.fillMaxSize()
        ) {
            if (waitingApprovalOn != null) {
                item {
                    WaitingApprovalCard(peerName = waitingApprovalOn!!, onCancel = ::cancelActive)
                }
            }

            if (progress != null) {
                val p = progress!!
                val hub = activeHubName
                val title = when {
                    hub != null && p.totalItems > 1 -> "Buffering on $hub (${p.itemIndex + 1}/${p.totalItems})"
                    hub != null -> "Buffering on $hub"
                    p.totalItems > 1 -> "Sending ${p.itemIndex + 1} of ${p.totalItems}"
                    else -> "Sending"
                }
                item {
                    FerryProgressCard(
                        title = title,
                        subtitle = p.currentFile,
                        fraction = p.fraction,
                        detailLeft = "${FerryValidation.humanBytes(p.bytesSent)} / ${FerryValidation.humanBytes(p.totalBytes)}",
                        detailRight = listOfNotNull(p.speedText, p.etaText).joinToString(" · "),
                        onCancel = ::cancelActive
                    )
                }
            }

            // Visible Nearby Fleets (when not yet in a Fleet — tap Request to Join!)
            if (!hasFleet && nearbyFleets.isNotEmpty()) {
                item {
                    SectionHeader("Nearby Fleets", "Long-term auto-accept")
                }
                items(nearbyFleets.size, key = { "fleet-${nearbyFleets[it].fleetId}" }) { idx ->
                    val fleet = nearbyFleets[idx]
                    NearbyFleetCard(
                        fleet = fleet,
                        onRequestJoin = { joiningFleet = fleet }
                    )
                }
            }

            if (peers.isEmpty()) {
                item {
                    EmptyDiscoveryCard(
                        isScanning = isScanning,
                        hasFleet = hasFleet,
                        onScanAgain = { app.discovery.refresh() },
                        onAddHost = { showAddHost = true },
                        onCreateFleet = { showCreateFleet = true }
                    )
                }
            } else {
                if (myDevices.isNotEmpty()) {
                    item {
                        SectionHeader(app.store.effectiveFleetName, "${myDevices.count { it.online }} online")
                    }
                    items(myDevices.size, key = { myDevices[it].deviceId }) { idx ->
                        val peer = myDevices[idx]
                        val fallbackHub = if (!peer.online) hubFor(peer) else null
                        DeviceCard(
                            peer = peer,
                            fallbackHubName = fallbackHub?.name,
                            isSelected = (peer.online || fallbackHub != null) && selectedPeer?.deviceId == peer.deviceId,
                            onSelect = {
                                selectedPeerId = peer.deviceId
                                app.store.setLastPeerId(peer.deviceId)
                            },
                            onOpenPin = { onOpenPairPin(peer) }
                        )
                    }
                }

                if (nearbyPeers.isNotEmpty()) {
                    item {
                        SectionHeader(
                            "Nearby Devices",
                            "One-off AirDrop transfers"
                        )
                    }
                    items(nearbyPeers.size, key = { nearbyPeers[it].deviceId }) { idx ->
                        val peer = nearbyPeers[idx]
                        DeviceCard(
                            peer = peer,
                            fallbackHubName = null,
                            isSelected = peer.online && selectedPeer?.deviceId == peer.deviceId,
                            onSelect = {
                                selectedPeerId = peer.deviceId
                                app.store.setLastPeerId(peer.deviceId)
                            },
                            onOpenPin = { onOpenPairPin(peer) }
                        )
                    }
                }
            }

            selectedPeer?.let { peer ->
                if (peer.accessState == PeerAccessState.LOCKED) {
                    item {
                        LockedPeerCard(
                            peer = peer,
                            onScanQr = onOpenPairQr,
                            onEnterPin = { onOpenPairPin(peer) }
                        )
                    }
                } else {
                    item {
                        DestinationStrip(
                            peer = peer,
                            selected = destination,
                            onSelect = { opt ->
                                destination = opt
                                app.store.setPreferredDestination(opt, peer.deviceId)
                            }
                        )
                    }
                    item {
                        SendActionGrid(
                            peer = peer,
                            offlineHubName = if (!peer.online) hubFor(peer)?.name else null,
                            enabled = !isSending,
                            onPickMedia = {
                                mediaPicker.launch(
                                    PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
                                )
                            },
                            onPickFiles = {
                                filePicker.launch(arrayOf("*/*"))
                            },
                            onSendClipboard = {
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                val clip = cm.primaryClip
                                if (clip == null || clip.itemCount == 0) {
                                    onToast(FerryToast(FerryToast.Kind.ERROR, "Clipboard is empty"))
                                } else {
                                    val uris = buildList {
                                        for (i in 0 until clip.itemCount) {
                                            clip.getItemAt(i)?.uri?.let { add(it) }
                                        }
                                    }
                                    if (uris.isNotEmpty()) {
                                        sendClipboardUrisTo(peer, uris)
                                    } else {
                                        val first = clip.getItemAt(0)
                                        val text = first.text?.toString()
                                            ?: first.htmlText
                                            ?: first.coerceToText(context)?.toString()
                                        if (text.isNullOrEmpty()) {
                                            onToast(FerryToast(FerryToast.Kind.ERROR, "Clipboard is empty"))
                                        } else {
                                            sendTextTo(peer, text, saveAsFile = false)
                                        }
                                    }
                                }
                            },
                            onComposeText = { showTextSheet = true }
                        )
                    }
                }
            }

            item { Spacer(Modifier.height(16.dp)) }
        }
    }

    if (showAddHost) {
        AddHostSheet(
            store = app.store,
            discovery = app.discovery,
            onAdded = { onToast(FerryToast(FerryToast.Kind.SUCCESS, it)) },
            onDismiss = { showAddHost = false }
        )
    }

    if (showTextSheet && selectedPeer != null) {
        SendTextBottomSheet(
            peerName = selectedPeer.name,
            onSend = { text, save ->
                showTextSheet = false
                sendTextTo(selectedPeer, text, saveAsFile = save)
            },
            onDismiss = { showTextSheet = false }
        )
    }

    joiningFleet?.let { fleet ->
        FleetJoinWaitingSheet(
            fleet = fleet,
            store = app.store,
            onJoined = { msg ->
                app.refreshAdvertisement()
                app.discovery.refresh()
                onToast(FerryToast(FerryToast.Kind.SUCCESS, msg))
            },
            onError = { err ->
                onToast(FerryToast(FerryToast.Kind.ERROR, err))
            },
            onDismiss = { joiningFleet = null }
        )
    }

    if (showCreateFleet) {
        CreateFleetSheet(
            defaultName = "${state.deviceName}'s Fleet",
            onCreate = { name, visible ->
                app.store.createFleet(name, visible)
                app.refreshAdvertisement()
                app.discovery.refresh()
                showCreateFleet = false
                onToast(FerryToast(FerryToast.Kind.SUCCESS, "Created Fleet \"$name\""))
            },
            onDismiss = { showCreateFleet = false }
        )
    }
}

fun buildUploadItemFromUri(context: Context, uri: Uri, index: Int): FerryUploadItem {
    val cr = context.contentResolver
    var name: String? = null
    var size: Long = -1L
    runCatching {
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                if (nameIdx >= 0) name = c.getString(nameIdx)
                if (sizeIdx >= 0 && !c.isNull(sizeIdx)) size = c.getLong(sizeIdx)
            }
        }
    }
    if (size < 0L) {
        size = runCatching {
            cr.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1L
        }.getOrDefault(-1L)
    }
    if (size < 0L) {
        // Fallback: count bytes once
        size = cr.openInputStream(uri)?.use { inp ->
            val buf = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val n = inp.read(buf)
                if (n <= 0) break
                total += n
            }
            total
        } ?: 0L
    }
    val mime = runCatching { cr.getType(uri) }.getOrNull()
    val mimeExt = mime?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }
        ?.takeIf { it.isNotBlank() }
    val rawName = name ?: uri.lastPathSegment?.takeIf { it.isNotBlank() }
    val fallbackName = if (mimeExt != null) "item_${index + 1}.$mimeExt" else "item_${index + 1}.bin"
    val withExt = when {
        rawName == null -> fallbackName
        !rawName.contains('.') && mimeExt != null -> "$rawName.$mimeExt"
        else -> rawName
    }
    val safeName = FerryValidation.sanitizeFilename(withExt, fallback = fallbackName)
    return FerryUploadItem(
        filename = safeName,
        size = size,
        openStream = {
            cr.openInputStream(uri) ?: throw java.io.IOException("Cannot open $safeName")
        }
    )
}

private fun stageClipboardUri(
    context: Context,
    uri: Uri,
    index: Int,
    stagedOut: MutableList<File>
): FerryUploadItem {
    val cr = context.contentResolver
    val mime = runCatching { cr.getType(uri) }.getOrNull()
    val ext = mime?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }
        ?.takeIf { it.isNotBlank() }
        ?: if (mime?.startsWith("image/") == true) "png" else "bin"
    var displayName: String? = null
    runCatching {
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) displayName = c.getString(idx)
            }
        }
    }
    val stamp = System.currentTimeMillis() / 1000L
    val defaultName = if (mime?.startsWith("image/") == true) {
        "clipboard-image-$stamp.$ext"
    } else {
        "clipboard-${index + 1}-$stamp.$ext"
    }
    val raw = displayName?.takeIf { it.isNotBlank() } ?: defaultName
    val withExt = if (!raw.contains('.')) "$raw.$ext" else raw
    val safeName = FerryValidation.sanitizeFilename(withExt, fallback = defaultName)

    val tmp = File(context.cacheDir, "ferry-clip-${UUID.randomUUID()}-$safeName")
    stagedOut.add(tmp)
    val inp = cr.openInputStream(uri)
        ?: throw java.io.IOException("Cannot read clipboard item ($safeName)")
    inp.use { src ->
        FileOutputStream(tmp).use { dst ->
            src.copyTo(dst, 64 * 1024)
        }
    }
    return FerryUploadItem(
        filename = safeName,
        size = tmp.length(),
        openStream = { FileInputStream(tmp) }
    )
}

@Composable
private fun DeviceCard(
    peer: FerryPeer,
    fallbackHubName: String?,
    isSelected: Boolean,
    onSelect: () -> Unit,
    onOpenPin: () -> Unit
) {
    val isSelectable = peer.online || fallbackHubName != null
    val border = when {
        isSelected && fallbackHubName != null -> FerryColors.Cyan.copy(alpha = 0.55f)
        isSelected && peer.accessState == PeerAccessState.LOCKED -> FerryColors.Amber.copy(alpha = 0.55f)
        isSelected -> FerryColors.Lime.copy(alpha = 0.55f)
        else -> FerryColors.Hairline
    }
    val statusColor = when {
        !peer.online -> FerryColors.Sub
        peer.accessState == PeerAccessState.TRUSTED -> FerryColors.Lime
        peer.accessState == PeerAccessState.LOCKED -> FerryColors.Amber
        else -> FerryColors.Cyan
    }

    Surface(
        color = if (isSelected) FerryColors.SurfaceSelected else FerryColors.Surface,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(if (isSelected) 1.25.dp else 1.dp, border),
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (isSelectable) 1f else 0.6f)
            .clip(RoundedCornerShape(16.dp))
            .clickable(enabled = isSelectable, onClick = onSelect)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp)
        ) {
            FerryPeerAvatar(peer = peer, isSelected = isSelected)
            Spacer(Modifier.width(12.dp))
            Column(modifier = Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        text = peer.name,
                        color = if (isSelectable) FerryColors.Ink else FerryColors.Sub,
                        fontWeight = FontWeight.SemiBold,
                        fontSize = 15.5.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false)
                    )
                    if (peer.online && peer.fleetVerified && peer.canBuffer) {
                        Spacer(Modifier.width(6.dp))
                        Surface(
                            color = FerryColors.Cyan.copy(alpha = 0.16f),
                            shape = CircleShape
                        ) {
                            Text(
                                text = "HUB",
                                color = FerryColors.Cyan,
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp)
                            )
                        }
                    }
                    if (peer.inviting) {
                        Spacer(Modifier.width(6.dp))
                        Surface(
                            color = FerryColors.Lime.copy(alpha = 0.2f),
                            shape = CircleShape,
                            modifier = Modifier
                                .clip(CircleShape)
                                .clickable(onClick = onOpenPin)
                        ) {
                            Text(
                                text = "PIN OPEN",
                                color = FerryColors.Lime,
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp)
                            )
                        }
                    }
                }
                Spacer(Modifier.height(2.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (fallbackHubName != null) {
                        Text("Offline", color = FerryColors.Sub, fontSize = 12.sp)
                        Text(" · ", color = FerryColors.Sub.copy(alpha = 0.5f), fontSize = 12.sp)
                        Text(
                            text = "Via hub $fallbackHubName",
                            color = FerryColors.Cyan,
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    } else {
                        Text(
                            text = if (peer.online) peer.accessState.label else "Offline",
                            color = statusColor,
                            fontSize = 12.sp
                        )
                        Text(" · ", color = FerryColors.Sub.copy(alpha = 0.5f), fontSize = 12.sp)
                        Text(
                            text = peer.via.label,
                            color = if (peer.via == ReachVia.TAILSCALE) FerryColors.Cyan else FerryColors.Sub,
                            fontSize = 12.sp
                        )
                        Text(
                            text = " · ${peer.host}",
                            color = FerryColors.Sub.copy(alpha = 0.8f),
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
            }
            if (isSelectable) {
                Spacer(Modifier.width(6.dp))
                if (peer.online && peer.accessState == PeerAccessState.LOCKED) {
                    Icon(
                        Icons.Rounded.Lock,
                        contentDescription = "Locked",
                        tint = if (isSelected) FerryColors.Amber else FerryColors.Sub,
                        modifier = Modifier.size(18.dp)
                    )
                } else if (isSelected) {
                    Icon(
                        Icons.Rounded.CheckCircle,
                        contentDescription = "Selected",
                        tint = if (fallbackHubName != null) FerryColors.Cyan else FerryColors.Lime,
                        modifier = Modifier.size(22.dp)
                    )
                }
            }
        }
    }
}

@Composable
private fun DestinationStrip(
    peer: FerryPeer,
    selected: FerryDestination,
    onSelect: (FerryDestination) -> Unit
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SectionHeader("Destination on ${peer.name}")
        Row(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState())
        ) {
            for (opt in peer.options) {
                val active = opt == selected
                val icon = when {
                    opt.isTemporary -> Icons.Rounded.Schedule
                    opt == FerryDestination.Inbox -> Icons.Rounded.Inbox
                    else -> Icons.Rounded.Folder
                }
                Surface(
                    color = if (active) FerryColors.Lime else FerryColors.Surface,
                    shape = CircleShape,
                    border = BorderStroke(1.dp, if (active) FerryColors.Lime else FerryColors.Hairline),
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable { onSelect(opt) }
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.padding(horizontal = 13.dp, vertical = 8.dp)
                    ) {
                        Icon(
                            icon,
                            contentDescription = null,
                            tint = if (active) Color.Black else FerryColors.Ink,
                            modifier = Modifier.size(15.dp)
                        )
                        Spacer(Modifier.width(6.dp))
                        Text(
                            text = opt.chipLabel,
                            color = if (active) Color.Black else FerryColors.Ink,
                            fontSize = 13.5.sp,
                            fontWeight = FontWeight.SemiBold
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SendActionGrid(
    peer: FerryPeer,
    offlineHubName: String?,
    enabled: Boolean,
    onPickMedia: () -> Unit,
    onPickFiles: () -> Unit,
    onSendClipboard: () -> Unit,
    onComposeText: () -> Unit
) {
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        SectionHeader(
            if (offlineHubName != null) "Buffer for ${peer.name}" else "Send to ${peer.name}",
            offlineHubName?.let { "Via hub $it" }
        )
        if (offlineHubName != null) {
            Surface(
                color = FerryColors.Cyan.copy(alpha = 0.10f),
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                Text(
                    text = "${peer.name} is offline. Transfers buffer on $offlineHubName and deliver automatically once ${peer.name} reconnects.",
                    color = FerryColors.Sub,
                    fontSize = 12.sp,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp)
                )
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
            ActionTile(
                title = "Photos & Videos",
                subtitle = "Full resolution",
                icon = Icons.Rounded.PhotoLibrary,
                primary = true,
                enabled = enabled,
                onClick = onPickMedia,
                modifier = Modifier.weight(1f)
            )
            ActionTile(
                title = "Files",
                subtitle = "Browse Storage",
                icon = Icons.Rounded.Folder,
                primary = false,
                enabled = enabled,
                onClick = onPickFiles,
                modifier = Modifier.weight(1f)
            )
        }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
            ActionTile(
                title = "Clipboard",
                subtitle = "Text or image",
                icon = Icons.Rounded.ContentPaste,
                primary = false,
                enabled = enabled,
                onClick = onSendClipboard,
                modifier = Modifier.weight(1f)
            )
            ActionTile(
                title = "Text or Link",
                subtitle = "Compose snippet",
                icon = Icons.Rounded.TextFields,
                primary = false,
                enabled = enabled,
                onClick = onComposeText,
                modifier = Modifier.weight(1f)
            )
        }
    }
}

@Composable
private fun ActionTile(
    title: String,
    subtitle: String,
    icon: ImageVector,
    primary: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    Surface(
        color = if (primary) FerryColors.Lime else FerryColors.Surface,
        shape = RoundedCornerShape(18.dp),
        border = BorderStroke(1.dp, if (primary) FerryColors.Lime else FerryColors.Hairline),
        modifier = modifier
            .height(114.dp)
            .alpha(if (enabled) 1f else 0.5f)
            .clip(RoundedCornerShape(18.dp))
            .clickable(enabled = enabled, onClick = onClick)
    ) {
        Column(
            verticalArrangement = Arrangement.SpaceBetween,
            modifier = Modifier.padding(14.dp)
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(38.dp)
                    .clip(RoundedCornerShape(11.dp))
                    .background(if (primary) Color.Black.copy(alpha = 0.14f) else FerryColors.Lime.copy(alpha = 0.14f))
            ) {
                Icon(
                    icon,
                    contentDescription = null,
                    tint = if (primary) Color.Black else FerryColors.Lime,
                    modifier = Modifier.size(20.dp)
                )
            }
            Column {
                Text(
                    text = title,
                    color = if (primary) Color.Black else FerryColors.Ink,
                    fontWeight = FontWeight.Bold,
                    fontSize = 15.sp,
                    maxLines = 1
                )
                Text(
                    text = subtitle,
                    color = if (primary) Color.Black.copy(alpha = 0.72f) else FerryColors.Sub,
                    fontSize = 12.sp,
                    maxLines = 1
                )
            }
        }
    }
}

@Composable
private fun NearbyFleetCard(
    fleet: DiscoveredFleet,
    onRequestJoin: () -> Unit
) {
    Surface(
        color = FerryColors.SurfaceSelected,
        shape = RoundedCornerShape(18.dp),
        border = BorderStroke(1.dp, FerryColors.Lime.copy(alpha = 0.45f)),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(14.dp)
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = fleet.fleetName,
                    color = FerryColors.Ink,
                    fontWeight = FontWeight.Bold,
                    fontSize = 16.sp
                )
                Spacer(Modifier.height(2.dp))
                val count = fleet.peers.count { it.online }
                val devWord = if (count == 1) "device" else "devices"
                Text(
                    text = "$count $devWord online · ${fleet.viaSummary}",
                    color = FerryColors.Sub,
                    fontSize = 12.sp
                )
            }
            Spacer(Modifier.width(10.dp))
            Button(
                enabled = fleet.approvers.isNotEmpty(),
                onClick = onRequestJoin,
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = CircleShape
            ) {
                Text(
                    text = if (fleet.approvers.isNotEmpty()) "Request to Join" else "No Approver",
                    fontWeight = FontWeight.Bold,
                    fontSize = 12.5.sp
                )
            }
        }
    }
}

@Composable
private fun EmptyDiscoveryCard(
    isScanning: Boolean,
    hasFleet: Boolean,
    onScanAgain: () -> Unit,
    onAddHost: () -> Unit,
    onCreateFleet: () -> Unit
) {
    Surface(
        color = FerryColors.Surface,
        shape = RoundedCornerShape(20.dp),
        border = BorderStroke(1.dp, FerryColors.Hairline),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 26.dp)
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(56.dp)
                    .clip(CircleShape)
                    .background(FerryColors.Lime.copy(alpha = 0.1f))
            ) {
                if (isScanning) {
                    CircularProgressIndicator(color = FerryColors.Lime, strokeWidth = 2.5.dp, modifier = Modifier.size(24.dp))
                } else {
                    Icon(Icons.Rounded.WifiFind, contentDescription = null, tint = FerryColors.Lime, modifier = Modifier.size(26.dp))
                }
            }
            Spacer(Modifier.height(14.dp))
            Text(
                text = if (isScanning) "Searching LAN & Tailscale…" else "No Ferry Devices Found",
                color = FerryColors.Ink,
                fontWeight = FontWeight.Bold,
                fontSize = 17.sp
            )
            Spacer(Modifier.height(4.dp))
            Text(
                text = "Ensure Ferry is running on your Mac, Linux, or iPhone on the same Wi-Fi, or add its Tailscale IP.",
                color = FerryColors.Sub,
                fontSize = 12.5.sp,
                textAlign = TextAlign.Center
            )
            Spacer(Modifier.height(16.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedButton(onClick = onScanAgain, shape = CircleShape) {
                    Text("Scan Again", color = FerryColors.Ink)
                }
                Button(
                    onClick = onAddHost,
                    colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                    shape = CircleShape
                ) {
                    Text("Add Tailscale IP", fontWeight = FontWeight.Bold)
                }
            }
            if (!hasFleet) {
                Spacer(Modifier.height(10.dp))
                TextButton(onClick = onCreateFleet) {
                    Text("First device? Create a Fleet", color = FerryColors.Lime, fontWeight = FontWeight.SemiBold)
                }
            }
        }
    }
}

@Composable
private fun LockedPeerCard(
    peer: FerryPeer,
    onScanQr: () -> Unit,
    onEnterPin: () -> Unit
) {
    Surface(
        color = FerryColors.Surface,
        shape = RoundedCornerShape(18.dp),
        border = BorderStroke(1.dp, FerryColors.Amber.copy(alpha = 0.35f)),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Text("${peer.name} only accepts Fleet devices", color = FerryColors.Ink, fontWeight = FontWeight.Bold, fontSize = 15.5.sp)
            Spacer(Modifier.height(4.dp))
            Text(
                text = "Join its Fleet with QR or a 6-digit PIN so your devices auto-accept transfers.",
                color = FerryColors.Sub,
                fontSize = 12.5.sp
            )
            Spacer(Modifier.height(14.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = onScanQr,
                    colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(Icons.Rounded.QrCodeScanner, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Scan QR", fontWeight = FontWeight.Bold)
                }
                OutlinedButton(
                    onClick = onEnterPin,
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(Icons.Rounded.Pin, contentDescription = null, tint = FerryColors.Ink, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Enter PIN", color = FerryColors.Ink)
                }
            }
        }
    }
}

@Composable
private fun WaitingApprovalCard(peerName: String, onCancel: () -> Unit) {
    Surface(
        color = FerryColors.SurfaceElevated,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, FerryColors.Cyan.copy(alpha = 0.35f)),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(14.dp)
        ) {
            CircularProgressIndicator(color = FerryColors.Cyan, strokeWidth = 2.5.dp, modifier = Modifier.size(22.dp))
            Spacer(Modifier.width(12.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text("Waiting for $peerName to accept…", color = FerryColors.Ink, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                Text("Tap “Accept & Always Trust” there once to join its Fleet.", color = FerryColors.Sub, fontSize = 12.sp)
            }
            TextButton(onClick = onCancel) {
                Text("Cancel", color = FerryColors.Amber, fontWeight = FontWeight.Bold)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SendTextBottomSheet(
    peerName: String,
    onSend: (String, Boolean) -> Unit,
    onDismiss: () -> Unit
) {
    var draft by remember { mutableStateOf("") }
    var saveAsFile by remember { mutableStateOf(false) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = FerryColors.Surface
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 10.dp)
        ) {
            Text("Send to $peerName", color = FerryColors.Ink, fontSize = 19.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                value = draft,
                onValueChange = { draft = it },
                placeholder = { Text("Paste a link, command, or note…") },
                minLines = 4,
                maxLines = 8,
                modifier = Modifier.fillMaxWidth()
            )
            Spacer(Modifier.height(10.dp))
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth()
            ) {
                Text("Also save as .txt file on receiver", color = FerryColors.Ink, fontSize = 13.5.sp)
                Switch(checked = saveAsFile, onCheckedChange = { saveAsFile = it })
            }
            Spacer(Modifier.height(14.dp))
            Button(
                enabled = draft.isNotBlank(),
                onClick = { onSend(draft, saveAsFile) },
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(48.dp)
            ) {
                Text("Send", fontWeight = FontWeight.Bold)
            }
            Spacer(Modifier.height(24.dp))
        }
    }
}
