package com.xorvo.ferry.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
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
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.automirrored.rounded.TextSnippet
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.Inbox
import androidx.compose.material.icons.rounded.OpenInBrowser
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import com.xorvo.ferry.FerryApp
import com.xorvo.ferry.core.FerryPolicy
import com.xorvo.ferry.core.FerryReceiverService
import com.xorvo.ferry.core.FerryValidation
import com.xorvo.ferry.core.ReceivedRecord
import java.io.File

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ReceiveTab(
    app: FerryApp,
    onToast: (FerryToast) -> Unit
) {
    val context = LocalContext.current
    val state by app.store.state.collectAsState()
    val isRunning by app.server.isRunning.collectAsState()
    val port by app.server.port.collectAsState()
    val localIps by app.server.localIps.collectAsState()
    val lastError by app.server.lastError.collectAsState()
    val incoming by app.server.incomingTransfer.collectAsState()

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(FerryColors.Canvas)
    ) {
        TopAppBar(
            title = { Text("Receive", fontWeight = FontWeight.Bold, fontSize = 26.sp, color = FerryColors.Ink) },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = FerryColors.Canvas)
        )

        LazyColumn(
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
            modifier = Modifier.fillMaxSize()
        ) {
            item {
                BeaconCard(
                    deviceName = state.deviceName,
                    isRunning = isRunning,
                    port = port,
                    policy = state.policy,
                    localIps = localIps,
                    lastError = lastError,
                    onToggleRunning = {
                        if (isRunning) {
                            FerryReceiverService.stop(context)
                        } else {
                            FerryReceiverService.start(context)
                        }
                    },
                    onSelectPolicy = { pol ->
                        app.store.setPolicy(pol)
                        app.refreshAdvertisement()
                    },
                    onCopyIp = { ip ->
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.setPrimaryClip(ClipData.newPlainText("Ferry IP", ip))
                        onToast(FerryToast(FerryToast.Kind.SUCCESS, "Copied $ip"))
                    }
                )
            }

            if (incoming != null) {
                val inc = incoming!!
                item {
                    FerryProgressCard(
                        title = "Receiving from ${inc.senderName}",
                        subtitle = if (inc.totalItems > 1) "${inc.currentFile} (${inc.itemIndex + 1} of ${inc.totalItems})" else inc.currentFile,
                        fraction = inc.fraction,
                        detailLeft = "${FerryValidation.humanBytes(inc.bytesReceived)} / ${FerryValidation.humanBytes(inc.totalBytes)}",
                        detailRight = inc.speedText
                    )
                }
            }

            item {
                SectionHeader("Received (${state.received.size})", "Saved in Downloads/Ferry")
            }

            if (state.received.isEmpty()) {
                item {
                    Surface(
                        color = FerryColors.Surface,
                        shape = RoundedCornerShape(18.dp),
                        border = BorderStroke(1.dp, FerryColors.Hairline),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            modifier = Modifier.padding(horizontal = 20.dp, vertical = 32.dp)
                        ) {
                            Icon(
                                Icons.Rounded.Inbox,
                                contentDescription = null,
                                tint = FerryColors.Sub.copy(alpha = 0.7f),
                                modifier = Modifier.size(30.dp)
                            )
                            Spacer(Modifier.height(8.dp))
                            Text("No transfers yet", color = FerryColors.Sub, fontWeight = FontWeight.Medium)
                            Spacer(Modifier.height(4.dp))
                            Text(
                                text = "Keep Ferry ready, then send files or text from your Mac, Linux, or iPhone.",
                                color = FerryColors.Sub.copy(alpha = 0.75f),
                                fontSize = 12.sp,
                                textAlign = TextAlign.Center
                            )
                        }
                    }
                }
            } else {
                items(state.received.size, key = { state.received[it].id }) { idx ->
                    val rec = state.received[idx]
                    ReceivedCard(
                        rec = rec,
                        onOpen = {
                            val intent = FerryReceiverService.buildOpenIntent(context, rec)
                            if (intent != null) {
                                runCatching { context.startActivity(intent) }
                                    .onFailure { onToast(FerryToast(FerryToast.Kind.ERROR, "No app found to open ${rec.title}")) }
                            }
                        },
                        onShare = {
                            shareReceived(context, rec)
                        },
                        onCopyText = { text ->
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                            cm.setPrimaryClip(ClipData.newPlainText("Ferry", text))
                            onToast(FerryToast(FerryToast.Kind.SUCCESS, "Copied to clipboard"))
                        },
                        onOpenUrl = { url ->
                            runCatching {
                                context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                            }
                        },
                        onKeep = {
                            if (app.store.keepTemporaryRecord(rec.id)) {
                                onToast(FerryToast(FerryToast.Kind.SUCCESS, "Saved to Downloads/Ferry"))
                            }
                        },
                        onDelete = {
                            app.store.removeReceived(rec.id)
                            onToast(FerryToast(FerryToast.Kind.INFO, "Removed from history"))
                        }
                    )
                }
            }

            item { Spacer(Modifier.height(16.dp)) }
        }
    }
}

@Composable
private fun BeaconCard(
    deviceName: String,
    isRunning: Boolean,
    port: Int,
    policy: FerryPolicy,
    localIps: List<String>,
    lastError: String?,
    onToggleRunning: () -> Unit,
    onSelectPolicy: (FerryPolicy) -> Unit,
    onCopyIp: (String) -> Unit
) {
    var policyExpanded by remember { mutableStateOf(false) }

    Surface(
        color = FerryColors.Surface,
        shape = RoundedCornerShape(20.dp),
        border = BorderStroke(1.dp, if (isRunning) FerryColors.Lime.copy(alpha = 0.28f) else FerryColors.Hairline),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(38.dp)
                        .clip(CircleShape)
                        .background(if (isRunning) FerryColors.Lime.copy(alpha = 0.16f) else Color.White.copy(alpha = 0.06f))
                ) {
                    Box(
                        modifier = Modifier
                            .size(11.dp)
                            .clip(CircleShape)
                            .background(if (isRunning) FerryColors.Lime else FerryColors.Coral)
                    )
                }
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = if (isRunning) "Ready to Receive" else "Receiver Paused",
                        color = FerryColors.Ink,
                        fontWeight = FontWeight.Bold,
                        fontSize = 16.sp
                    )
                    Text(
                        text = if (isRunning) "Visible as $deviceName on port $port" else "Tap Start to appear on nearby devices",
                        color = FerryColors.Sub,
                        fontSize = 12.sp
                    )
                }
                Surface(
                    color = if (isRunning) Color.White.copy(alpha = 0.1f) else FerryColors.Lime,
                    shape = CircleShape,
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable(onClick = onToggleRunning)
                ) {
                    Text(
                        text = if (isRunning) "Pause" else "Start",
                        color = if (isRunning) FerryColors.Ink else Color.Black,
                        fontWeight = FontWeight.Bold,
                        fontSize = 12.sp,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp)
                    )
                }
            }

            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                Box {
                    Surface(
                        color = FerryColors.Lime.copy(alpha = 0.14f),
                        shape = CircleShape,
                        modifier = Modifier
                            .clip(CircleShape)
                            .clickable { policyExpanded = true }
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
                        ) {
                            Icon(Icons.Rounded.Shield, contentDescription = null, tint = FerryColors.Lime, modifier = Modifier.size(13.dp))
                            Spacer(Modifier.width(5.dp))
                            Text(policy.shortName, color = FerryColors.Lime, fontWeight = FontWeight.SemiBold, fontSize = 12.sp)
                        }
                    }
                    DropdownMenu(expanded = policyExpanded, onDismissRequest = { policyExpanded = false }) {
                        for (pol in FerryPolicy.entries) {
                            DropdownMenuItem(
                                text = { Text(pol.displayName) },
                                onClick = {
                                    policyExpanded = false
                                    onSelectPolicy(pol)
                                }
                            )
                        }
                    }
                }

                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .weight(1f)
                        .horizontalScroll(rememberScrollState())
                ) {
                    for (ip in localIps) {
                        val isTs = FerryValidation.isTailscaleIp(ip)
                        Surface(
                            color = Color.White.copy(alpha = 0.06f),
                            shape = CircleShape,
                            modifier = Modifier
                                .clip(CircleShape)
                                .clickable { onCopyIp(ip) }
                        ) {
                            Text(
                                text = "${if (isTs) "TS" else "LAN"} $ip",
                                color = if (isTs) FerryColors.Cyan else FerryColors.Sub,
                                fontSize = 11.sp,
                                fontFamily = FontFamily.Monospace,
                                modifier = Modifier.padding(horizontal = 9.dp, vertical = 6.dp)
                            )
                        }
                    }
                }
            }

            if (lastError != null) {
                Text(lastError, color = FerryColors.Coral, fontSize = 12.sp)
            }
        }
    }
}

@Composable
private fun ReceivedCard(
    rec: ReceivedRecord,
    onOpen: () -> Unit,
    onShare: () -> Unit,
    onCopyText: (String) -> Unit,
    onOpenUrl: (String) -> Unit,
    onKeep: () -> Unit,
    onDelete: () -> Unit
) {
    val icon = when (rec.kind) {
        "text" -> Icons.AutoMirrored.Rounded.TextSnippet
        "folder" -> Icons.Rounded.Folder
        else -> Icons.Rounded.Description
    }
    val expLabel = rec.remainingExpiryLabel()

    Surface(
        color = FerryColors.Surface,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, FerryColors.Hairline),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.padding(14.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(40.dp)
                        .clip(RoundedCornerShape(11.dp))
                        .background(FerryColors.Lime.copy(alpha = 0.12f))
                ) {
                    Icon(icon, contentDescription = null, tint = FerryColors.Lime, modifier = Modifier.size(20.dp))
                }
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            text = rec.title,
                            color = FerryColors.Ink,
                            fontWeight = FontWeight.SemiBold,
                            fontSize = 14.5.sp,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f)
                        )
                        if (expLabel != null) {
                            Spacer(Modifier.width(6.dp))
                            Surface(color = FerryColors.Amber.copy(alpha = 0.18f), shape = CircleShape) {
                                Text(
                                    text = expLabel,
                                    color = FerryColors.Amber,
                                    fontSize = 10.5.sp,
                                    fontWeight = FontWeight.Bold,
                                    modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp)
                                )
                            }
                        }
                    }
                    Text(
                        text = "From ${rec.senderName} · ${FerryValidation.humanBytes(rec.size)}",
                        color = FerryColors.Sub,
                        fontSize = 12.sp
                    )
                }
            }

            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
            ) {
                rec.detectedUrl?.let { url ->
                    ActionChip("Open Link", Icons.Rounded.OpenInBrowser, accent = true) { onOpenUrl(url) }
                }
                rec.textContent?.let { txt ->
                    ActionChip("Copy", Icons.Rounded.ContentCopy, accent = rec.detectedUrl == null) { onCopyText(txt) }
                }
                if (rec.kind == "file") {
                    ActionChip("Open", Icons.AutoMirrored.Rounded.OpenInNew, accent = true, onClick = onOpen)
                    ActionChip("Share", Icons.Rounded.Share, accent = false, onClick = onShare)
                }
                if (rec.isTemporary && rec.kind == "file") {
                    ActionChip("Keep", Icons.Rounded.PushPin, accent = false, onClick = onKeep)
                }
                ActionChip("Remove", Icons.Rounded.Delete, accent = false, onClick = onDelete)
            }
        }
    }
}

@Composable
private fun ActionChip(
    label: String,
    icon: ImageVector,
    accent: Boolean,
    onClick: () -> Unit
) {
    Surface(
        color = if (accent) FerryColors.Lime else Color.White.copy(alpha = 0.08f),
        shape = CircleShape,
        modifier = Modifier
            .clip(CircleShape)
            .clickable(onClick = onClick)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp)
        ) {
            Icon(
                icon,
                contentDescription = null,
                tint = if (accent) Color.Black else FerryColors.Ink,
                modifier = Modifier.size(14.dp)
            )
            Spacer(Modifier.width(5.dp))
            Text(
                text = label,
                color = if (accent) Color.Black else FerryColors.Ink,
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold
            )
        }
    }
}

private fun shareReceived(context: Context, rec: ReceivedRecord) {
    val uri: Uri? = when {
        rec.contentUri != null -> Uri.parse(rec.contentUri)
        rec.localPath != null -> {
            val f = File(rec.localPath)
            if (f.exists()) FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f) else null
        }
        else -> null
    }
    if (uri == null) return
    val send = Intent(Intent.ACTION_SEND).apply {
        type = rec.mimeType ?: "*/*"
        putExtra(Intent.EXTRA_STREAM, uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    context.startActivity(Intent.createChooser(send, rec.title))
}
