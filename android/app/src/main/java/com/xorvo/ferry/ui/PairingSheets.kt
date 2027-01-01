package com.xorvo.ferry.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.TextSnippet
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.xorvo.ferry.core.FerryClient
import com.xorvo.ferry.core.FerryDiscovery
import com.xorvo.ferry.core.FerryPeer
import com.xorvo.ferry.core.FerryServer
import com.xorvo.ferry.core.FerryStore
import com.xorvo.ferry.core.OfferDecision
import com.xorvo.ferry.core.OfferKind
import com.xorvo.ferry.core.PendingIncomingOffer
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IncomingOfferSheet(
    offer: PendingIncomingOffer,
    onDecide: (OfferDecision) -> Unit
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(
        onDismissRequest = { onDecide(OfferDecision.DECLINE) },
        sheetState = sheetState,
        containerColor = FerryColors.Surface
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 12.dp)
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(68.dp)
                    .clip(CircleShape)
                    .background(FerryColors.Lime.copy(alpha = 0.14f))
            ) {
                val icon = when (offer.kind) {
                    OfferKind.TEXT -> Icons.AutoMirrored.Rounded.TextSnippet
                    OfferKind.FOLDER -> Icons.Rounded.Folder
                    OfferKind.FILES -> Icons.Rounded.Description
                }
                Icon(icon, contentDescription = null, tint = FerryColors.Lime, modifier = Modifier.size(32.dp))
            }
            Spacer(Modifier.height(14.dp))
            Text("${offer.senderName} wants to send", color = FerryColors.Sub, fontSize = 14.sp)
            Spacer(Modifier.height(4.dp))
            Text(
                text = offer.summary,
                color = FerryColors.Ink,
                fontSize = 18.sp,
                fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center
            )
            Spacer(Modifier.height(4.dp))
            Text("Destination: ${offer.destinationLabel}", color = FerryColors.Sub, fontSize = 12.sp)
            Spacer(Modifier.height(20.dp))

            Button(
                onClick = { onDecide(OfferDecision.ACCEPT_AND_TRUST) },
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(48.dp)
            ) {
                Text("Accept & Always Trust", fontWeight = FontWeight.Bold)
            }
            Spacer(Modifier.height(10.dp))
            OutlinedButton(
                onClick = { onDecide(OfferDecision.ACCEPT) },
                shape = RoundedCornerShape(14.dp),
                border = BorderStroke(1.dp, FerryColors.Hairline),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(46.dp)
            ) {
                Text("Accept Once", color = FerryColors.Ink, fontWeight = FontWeight.SemiBold)
            }
            Spacer(Modifier.height(6.dp))
            TextButton(onClick = { onDecide(OfferDecision.DECLINE) }) {
                Text("Decline", color = FerryColors.Coral, fontWeight = FontWeight.SemiBold)
            }
            Spacer(Modifier.height(6.dp))
            Text(
                text = "“Always Trust” pairs your devices once so future transfers arrive automatically.",
                color = FerryColors.Sub,
                fontSize = 11.5.sp,
                textAlign = TextAlign.Center
            )
            Spacer(Modifier.height(20.dp))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun InviteDeviceSheet(
    store: FerryStore,
    server: FerryServer,
    onCopied: (String) -> Unit,
    onDismiss: () -> Unit
) {
    val context = LocalContext.current
    val pin by server.activeInvitePin.collectAsState()
    val expMs by server.inviteExpiresAtMs.collectAsState()
    val fleetKey = remember(store.current.fleetKeyHex) { store.ensureFleetKey() }
    val qrBitmap = remember(fleetKey.token) { QrCodeRenderer.render(fleetKey.token, 520) }
    var nowMs by remember { mutableLongStateOf(System.currentTimeMillis()) }

    LaunchedEffect(expMs) {
        while (true) {
            nowMs = System.currentTimeMillis()
            delay(1000L)
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = FerryColors.Surface
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp, vertical = 12.dp)
        ) {
            Text("Pair Another Device", color = FerryColors.Ink, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(6.dp))
            Text(
                text = "Scan this QR code or enter the 6-digit PIN on your Mac, Linux, iPhone, or Android device.",
                color = FerryColors.Sub,
                fontSize = 12.5.sp,
                textAlign = TextAlign.Center
            )
            Spacer(Modifier.height(18.dp))

            if (qrBitmap != null) {
                Surface(
                    color = Color.White,
                    shape = RoundedCornerShape(18.dp),
                    modifier = Modifier.size(220.dp)
                ) {
                    Image(
                        bitmap = qrBitmap.asImageBitmap(),
                        contentDescription = "Ferry Pairing QR",
                        modifier = Modifier.padding(12.dp)
                    )
                }
            }

            if (pin != null) {
                Spacer(Modifier.height(18.dp))
                Text("6-DIGIT LAN PIN", color = FerryColors.Sub, fontSize = 11.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(4.dp))
                Text(
                    text = "${pin!!.take(3)}  ${pin!!.drop(3)}",
                    color = FerryColors.Lime,
                    fontSize = 36.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace
                )
                val remSec = ((expMs ?: nowMs) - nowMs).coerceAtLeast(0L) / 1000L
                Text(
                    text = String.format("Expires in %d:%02d", remSec / 60, remSec % 60),
                    color = FerryColors.Sub,
                    fontSize = 12.sp
                )
            }

            Spacer(Modifier.height(18.dp))
            Button(
                onClick = {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("Ferry Pair Link", fleetKey.token))
                    onCopied("Pair link copied")
                },
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(46.dp)
            ) {
                Icon(Icons.Rounded.ContentCopy, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp))
                Text("Copy Pair Link", fontWeight = FontWeight.Bold)
            }
            Spacer(Modifier.height(24.dp))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PinJoinSheet(
    store: FerryStore,
    discovery: FerryDiscovery,
    preselectedPeer: FerryPeer?,
    onPaired: (String) -> Unit,
    onDismiss: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val peers by discovery.peers.collectAsState()
    val invitingPeers = peers.filter { it.online && it.inviting }
    val onlinePeers = peers.filter { it.online }

    var selectedPeer by remember {
        mutableStateOf(preselectedPeer ?: invitingPeers.firstOrNull() ?: onlinePeers.firstOrNull())
    }
    var manualHost by remember { mutableStateOf("") }
    var pinDigits by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var errText by remember { mutableStateOf<String?>(null) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = FerryColors.Surface
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 12.dp)
        ) {
            Text("Join with 6-Digit PIN", color = FerryColors.Ink, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(6.dp))
            Text(
                text = "Run “ferry invite” or open Pair Device on your other device, then enter its 6-digit PIN.",
                color = FerryColors.Sub,
                fontSize = 12.5.sp
            )
            Spacer(Modifier.height(14.dp))

            if (selectedPeer != null) {
                Surface(
                    color = FerryColors.SurfaceElevated,
                    shape = RoundedCornerShape(12.dp),
                    border = BorderStroke(1.dp, FerryColors.Hairline),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.padding(12.dp)
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(selectedPeer!!.name, color = FerryColors.Ink, fontWeight = FontWeight.SemiBold)
                            Text(
                                "${selectedPeer!!.host}:${selectedPeer!!.port}",
                                color = FerryColors.Sub,
                                fontSize = 12.sp,
                                fontFamily = FontFamily.Monospace
                            )
                        }
                        if (onlinePeers.size > 1) {
                            TextButton(onClick = {
                                val idx = onlinePeers.indexOfFirst { it.deviceId == selectedPeer?.deviceId }
                                selectedPeer = onlinePeers[(idx + 1) % onlinePeers.size]
                            }) {
                                Text("Switch", color = FerryColors.Lime)
                            }
                        }
                    }
                }
                Spacer(Modifier.height(10.dp))
            }

            OutlinedTextField(
                value = manualHost,
                onValueChange = { manualHost = it },
                label = { Text(if (selectedPeer == null) "Host IP (e.g. 192.168.50.10)" else "Or override IP (optional)") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
            Spacer(Modifier.height(12.dp))

            OutlinedTextField(
                value = pinDigits,
                onValueChange = { raw -> pinDigits = raw.filter { it.isDigit() }.take(6) },
                label = { Text("6-digit PIN") },
                singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                modifier = Modifier.fillMaxWidth()
            )

            if (errText != null) {
                Spacer(Modifier.height(8.dp))
                Text(errText!!, color = FerryColors.Coral, fontSize = 12.5.sp)
            }

            Spacer(Modifier.height(16.dp))
            Button(
                enabled = !busy && pinDigits.length == 6 && (selectedPeer != null || manualHost.isNotBlank()),
                onClick = {
                    busy = true
                    errText = null
                    scope.launch {
                        val target = if (manualHost.isNotBlank()) {
                            FerryDiscovery.parseHostPort(manualHost.trim())
                        } else {
                            selectedPeer?.let { it.host to it.port }
                        }
                        if (target == null) {
                            errText = "Invalid host address"
                            busy = false
                            return@launch
                        }
                        val client = FerryClient(target.first, target.second, store.deviceId, store.fleetKey, 10L)
                        runCatching { client.joinViaPin(store.deviceName, pinDigits) }
                            .onSuccess { key ->
                                store.setFleetKey(key)
                                discovery.refresh()
                                onPaired("Paired with My Devices")
                                onDismiss()
                            }
                            .onFailure { e ->
                                errText = e.message ?: "Pairing failed"
                                busy = false
                            }
                    }
                },
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(48.dp)
            ) {
                if (busy) {
                    CircularProgressIndicator(color = Color.Black, strokeWidth = 2.dp, modifier = Modifier.size(18.dp))
                } else {
                    Text("Pair Device", fontWeight = FontWeight.Bold)
                }
            }
            Spacer(Modifier.height(24.dp))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddHostSheet(
    store: FerryStore,
    discovery: FerryDiscovery,
    onAdded: (String) -> Unit,
    onDismiss: () -> Unit
) {
    val scope = rememberCoroutineScope()
    var hostInput by remember { mutableStateOf("") }
    var probing by remember { mutableStateOf(false) }
    var statusMsg by remember { mutableStateOf<String?>(null) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = FerryColors.Surface
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 12.dp)
        ) {
            Text("Add LAN or Tailscale Host", color = FerryColors.Ink, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(6.dp))
            Text(
                text = "Enter a Tailscale 100.x IP or LAN IP (e.g. 100.77.61.100 or 192.168.50.10).",
                color = FerryColors.Sub,
                fontSize = 12.5.sp
            )
            Spacer(Modifier.height(14.dp))

            OutlinedTextField(
                value = hostInput,
                onValueChange = { hostInput = it },
                label = { Text("IP address or host:port") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
            if (statusMsg != null) {
                Spacer(Modifier.height(8.dp))
                Text(statusMsg!!, color = FerryColors.Amber, fontSize = 12.5.sp)
            }
            Spacer(Modifier.height(16.dp))

            Button(
                enabled = !probing && hostInput.isNotBlank(),
                onClick = {
                    val trimmed = hostInput.trim()
                    probing = true
                    statusMsg = null
                    scope.launch {
                        val peer = discovery.probeAddress(trimmed)
                        store.addManualHost(trimmed)
                        discovery.refresh()
                        if (peer != null) {
                            onAdded("Found ${peer.name} (${peer.host})")
                            onDismiss()
                        } else {
                            statusMsg = "Saved $trimmed (not reachable right now — will connect when online)"
                            probing = false
                        }
                    }
                },
                colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(48.dp)
            ) {
                if (probing) {
                    CircularProgressIndicator(color = Color.Black, strokeWidth = 2.dp, modifier = Modifier.size(18.dp))
                } else {
                    Text("Connect & Save", fontWeight = FontWeight.Bold)
                }
            }
            Spacer(Modifier.height(24.dp))
        }
    }
}
