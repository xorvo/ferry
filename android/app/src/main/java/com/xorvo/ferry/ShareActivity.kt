package com.xorvo.ferry

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.xorvo.ferry.core.FerryClient
import com.xorvo.ferry.core.FerryDestination
import com.xorvo.ferry.core.FerryValidation
import com.xorvo.ferry.core.TransferProgress
import com.xorvo.ferry.ui.FerryColors
import com.xorvo.ferry.ui.FerryPeerAvatar
import com.xorvo.ferry.ui.FerryProgressCard
import com.xorvo.ferry.ui.FerryTheme
import com.xorvo.ferry.ui.buildUploadItemFromUri
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Native Android System Share Sheet receiver (ACTION_SEND / ACTION_SEND_MULTIPLE).
 * Lets the user share photos, videos, files, or links from any app straight to a Ferry peer.
 */
class ShareActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val app = application as FerryApp
        app.discovery.startBrowsing()

        val sharedText = if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            intent.getStringExtra(Intent.EXTRA_TEXT)
        } else null

        val sharedUris: List<Uri> = when (intent?.action) {
            Intent.ACTION_SEND -> {
                val u = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
                listOfNotNull(u)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                list.orEmpty()
            }
            else -> emptyList()
        }

        if (sharedText == null && sharedUris.isEmpty()) {
            finish()
            return
        }

        setContent {
            FerryTheme {
                val scope = rememberCoroutineScope()
                val peers by app.discovery.peers.collectAsState()
                val isScanning by app.discovery.isScanning.collectAsState()
                val sendable = remember(peers) { peers.filter { it.canSend } }

                var selectedId by remember { mutableStateOf(app.store.current.lastPeerId) }
                val selectedPeer = sendable.firstOrNull { it.deviceId == selectedId } ?: sendable.firstOrNull()
                var destination by remember { mutableStateOf<FerryDestination>(FerryDestination.Inbox) }
                var sending by remember { mutableStateOf(false) }
                var progress by remember { mutableStateOf<TransferProgress?>(null) }
                var doneMsg by remember { mutableStateOf<String?>(null) }
                var errorMsg by remember { mutableStateOf<String?>(null) }

                LaunchedEffect(selectedPeer?.deviceId) {
                    val p = selectedPeer ?: return@LaunchedEffect
                    val pref = app.store.preferredDestination(p.deviceId)
                    destination = if (p.options.contains(pref)) pref else FerryDestination.Inbox
                }

                Box(
                    contentAlignment = Alignment.BottomCenter,
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color.Black.copy(alpha = 0.55f))
                        .clickable { if (!sending) finish() }
                ) {
                    Surface(
                        color = FerryColors.Surface,
                        shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp),
                        border = BorderStroke(1.dp, FerryColors.Hairline),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(enabled = false) {}
                    ) {
                        Column(
                            verticalArrangement = Arrangement.spacedBy(14.dp),
                            modifier = Modifier.padding(20.dp)
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text("Send with Ferry", color = FerryColors.Ink, fontWeight = FontWeight.Bold, fontSize = 19.sp)
                                    val sub = when {
                                        sharedUris.size == 1 -> "1 shared item"
                                        sharedUris.size > 1 -> "${sharedUris.size} shared items"
                                        else -> "Shared text / link"
                                    }
                                    Text(sub, color = FerryColors.Sub, fontSize = 12.5.sp)
                                }
                                IconButton(onClick = { finish() }) {
                                    Icon(Icons.Rounded.Close, contentDescription = "Close", tint = FerryColors.Sub)
                                }
                            }

                            if (doneMsg != null) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Icon(Icons.Rounded.CheckCircle, contentDescription = null, tint = FerryColors.Lime)
                                    Spacer(Modifier.width(10.dp))
                                    Text(doneMsg!!, color = FerryColors.Lime, fontWeight = FontWeight.SemiBold)
                                }
                            } else if (progress != null) {
                                val p = progress!!
                                FerryProgressCard(
                                    title = "Sending to ${selectedPeer?.name.orEmpty()}",
                                    subtitle = p.currentFile,
                                    fraction = p.fraction,
                                    detailLeft = "${FerryValidation.humanBytes(p.bytesSent)} / ${FerryValidation.humanBytes(p.totalBytes)}",
                                    detailRight = p.speedText
                                )
                            } else if (sendable.isEmpty()) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    if (isScanning) {
                                        CircularProgressIndicator(color = FerryColors.Lime, strokeWidth = 2.dp, modifier = Modifier.size(18.dp))
                                        Spacer(Modifier.width(10.dp))
                                        Text("Searching for Ferry devices…", color = FerryColors.Sub)
                                    } else {
                                        Text("No online Ferry devices found on LAN or Tailscale.", color = FerryColors.Sub)
                                    }
                                }
                            } else {
                                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    for (peer in sendable.take(4)) {
                                        val isSel = peer.deviceId == selectedPeer?.deviceId
                                        Surface(
                                            color = if (isSel) FerryColors.SurfaceSelected else FerryColors.Canvas,
                                            shape = RoundedCornerShape(14.dp),
                                            border = BorderStroke(1.dp, if (isSel) FerryColors.Lime.copy(alpha = 0.5f) else FerryColors.Hairline),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clip(RoundedCornerShape(14.dp))
                                                .clickable {
                                                    selectedId = peer.deviceId
                                                    app.store.setLastPeerId(peer.deviceId)
                                                }
                                        ) {
                                            Row(
                                                verticalAlignment = Alignment.CenterVertically,
                                                modifier = Modifier.padding(12.dp)
                                            ) {
                                                FerryPeerAvatar(peer = peer, isSelected = isSel)
                                                Spacer(Modifier.width(10.dp))
                                                Column(modifier = Modifier.weight(1f)) {
                                                    Text(peer.name, color = FerryColors.Ink, fontWeight = FontWeight.SemiBold)
                                                    Text("${peer.via.label} · ${peer.host}", color = FerryColors.Sub, fontSize = 12.sp)
                                                }
                                                if (isSel) {
                                                    Icon(Icons.Rounded.CheckCircle, contentDescription = null, tint = FerryColors.Lime)
                                                }
                                            }
                                        }
                                    }
                                }

                                selectedPeer?.let { peer ->
                                    Row(
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        modifier = Modifier.horizontalScroll(rememberScrollState())
                                    ) {
                                        for (opt in peer.options) {
                                            val active = opt == destination
                                            Surface(
                                                color = if (active) FerryColors.Lime else FerryColors.Canvas,
                                                shape = CircleShape,
                                                border = BorderStroke(1.dp, if (active) FerryColors.Lime else FerryColors.Hairline),
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .clickable { destination = opt }
                                            ) {
                                                Text(
                                                    text = opt.chipLabel,
                                                    color = if (active) Color.Black else FerryColors.Ink,
                                                    fontSize = 13.sp,
                                                    fontWeight = FontWeight.SemiBold,
                                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)
                                                )
                                            }
                                        }
                                    }
                                }

                                if (errorMsg != null) {
                                    Text(errorMsg!!, color = FerryColors.Coral, fontSize = 12.5.sp)
                                }

                                Button(
                                    enabled = !sending && selectedPeer != null,
                                    onClick = {
                                        val peer = selectedPeer ?: return@Button
                                        sending = true
                                        errorMsg = null
                                        scope.launch {
                                            val client = FerryClient(
                                                peer.host,
                                                peer.port,
                                                app.store.deviceId,
                                                app.store.fleetKey,
                                                120L,
                                                if (peer.useWifiSocketFactory) {
                                                    FerryClient.socketFactoryForHost(this@ShareActivity, peer.host)
                                                } else null
                                            )
                                            try {
                                                if (sharedUris.isNotEmpty()) {
                                                    val items = sharedUris.mapIndexed { idx, uri ->
                                                        buildUploadItemFromUri(this@ShareActivity, uri, idx)
                                                    }
                                                    val res = client.sendFiles(
                                                        senderName = app.store.deviceName,
                                                        files = items,
                                                        destination = destination,
                                                        onProgress = { progress = it }
                                                    )
                                                    doneMsg = if (res.saved.size == 1) {
                                                        "Sent ${res.saved[0].savedAs} → ${peer.name}"
                                                    } else {
                                                        "Sent ${res.saved.size} items → ${peer.name}"
                                                    }
                                                } else if (sharedText != null) {
                                                    client.sendText(app.store.deviceName, sharedText, destination)
                                                    doneMsg = "Sent text → ${peer.name}"
                                                }
                                                delay(1100L)
                                                finish()
                                            } catch (e: Exception) {
                                                errorMsg = e.message ?: "Transfer failed"
                                                sending = false
                                                progress = null
                                            }
                                        }
                                    },
                                    colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                                    shape = RoundedCornerShape(14.dp),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .height(48.dp)
                                ) {
                                    Text("Send to ${selectedPeer?.name.orEmpty()}", fontWeight = FontWeight.Bold)
                                }
                            }
                            Spacer(Modifier.height(6.dp))
                        }
                    }
                }
            }
        }
    }
}
