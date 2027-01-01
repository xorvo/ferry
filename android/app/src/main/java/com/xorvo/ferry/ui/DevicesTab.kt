package com.xorvo.ferry.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AddCircleOutline
import androidx.compose.material.icons.rounded.BugReport
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material.icons.rounded.Pin
import androidx.compose.material.icons.rounded.QrCode
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material.icons.rounded.SystemUpdate
import androidx.compose.material.icons.rounded.VerifiedUser
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.xorvo.ferry.BuildConfig
import com.xorvo.ferry.FerryApp
import com.xorvo.ferry.core.FerryCrashLog
import com.xorvo.ferry.core.FerryPolicy
import com.xorvo.ferry.core.FerryUpdater
import com.xorvo.ferry.core.FerryValidation
import com.xorvo.ferry.core.FleetKey
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DevicesTab(
    app: FerryApp,
    onToast: (FerryToast) -> Unit,
    onScanQr: () -> Unit,
    onOpenPin: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val state by app.store.state.collectAsState()
    val availableUpdate by app.availableUpdate.collectAsState()
    val fleetKey = remember(state.fleetKeyHex) { app.store.fleetKey }

    var showRenameDialog by remember { mutableStateOf(false) }
    var showCreateFleetSheet by remember { mutableStateOf(false) }
    var showRenameFleetDialog by remember { mutableStateOf(false) }
    var showTokenDialog by remember { mutableStateOf(false) }
    var showResetConfirm by remember { mutableStateOf(false) }
    var showInviteSheet by remember { mutableStateOf(false) }
    var showAddHost by remember { mutableStateOf(false) }
    var showCrashLog by remember { mutableStateOf(false) }
    val recentCrashes = remember { FerryCrashLog.crashCountLast7Days(context) }

    var checkingUpdate by remember { mutableStateOf(false) }
    var downloadingUpdate by remember { mutableStateOf(false) }
    var downloadProgress by remember { mutableFloatStateOf(0f) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(FerryColors.Canvas)
    ) {
        TopAppBar(
            title = { Text("Devices", fontWeight = FontWeight.Bold, fontSize = 26.sp, color = FerryColors.Ink) },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = FerryColors.Canvas)
        )

        LazyColumn(
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
            modifier = Modifier.fillMaxSize()
        ) {
            // App Update Banner (when a newer APK is on GitHub Releases)
            if (availableUpdate != null) {
                val upd = availableUpdate!!
                item {
                    Surface(
                        color = FerryColors.SurfaceSelected,
                        shape = RoundedCornerShape(18.dp),
                        border = BorderStroke(1.dp, FerryColors.Lime.copy(alpha = 0.5f)),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(modifier = Modifier.padding(14.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Rounded.SystemUpdate, contentDescription = null, tint = FerryColors.Lime)
                                Spacer(Modifier.width(10.dp))
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = "Ferry ${upd.versionName} Available",
                                        color = FerryColors.Ink,
                                        fontWeight = FontWeight.Bold
                                    )
                                    Text(
                                        text = "Signed APK · ${FerryValidation.humanBytes(upd.apkSize)}",
                                        color = FerryColors.Sub,
                                        fontSize = 12.sp
                                    )
                                }
                                Button(
                                    enabled = !downloadingUpdate,
                                    onClick = {
                                        downloadingUpdate = true
                                        downloadProgress = 0f
                                        scope.launch {
                                            val res = FerryUpdater.downloadAndInstall(context, upd) { p ->
                                                downloadProgress = p
                                            }
                                            downloadingUpdate = false
                                            res.onFailure { e ->
                                                onToast(FerryToast(FerryToast.Kind.ERROR, e.message ?: "Update failed"))
                                            }
                                        }
                                    },
                                    colors = ButtonDefaults.buttonColors(containerColor = FerryColors.Lime, contentColor = Color.Black),
                                    shape = RoundedCornerShape(10.dp)
                                ) {
                                    Text(if (downloadingUpdate) "Downloading…" else "Update", fontWeight = FontWeight.Bold)
                                }
                            }
                            if (downloadingUpdate) {
                                Spacer(Modifier.height(10.dp))
                                LinearProgressIndicator(
                                    progress = { downloadProgress },
                                    color = FerryColors.Lime,
                                    modifier = Modifier.fillMaxWidth()
                                )
                            }
                        }
                    }
                }
            }

            // Section: This Phone
            item {
                SectionHeader("This Phone")
                Spacer(Modifier.height(8.dp))
                SettingsCard {
                    SettingsRow(
                        icon = Icons.Rounded.Edit,
                        title = "Name",
                        trailing = state.deviceName,
                        onClick = { showRenameDialog = true }
                    )
                    HorizontalDivider(color = FerryColors.Hairline)
                    SettingsRow(
                        icon = Icons.Rounded.Shield,
                        title = "Receive Policy",
                        trailing = state.policy.shortName,
                        onClick = {
                            val entries = FerryPolicy.entries
                            val next = entries[(entries.indexOf(state.policy) + 1) % entries.size]
                            app.store.setPolicy(next)
                            app.refreshAdvertisement()
                            onToast(FerryToast(FerryToast.Kind.INFO, "Policy: ${next.displayName}"))
                        }
                    )
                    HorizontalDivider(color = FerryColors.Hairline)
                    SettingsRow(
                        icon = Icons.Rounded.Key,
                        title = "Device ID",
                        trailing = state.deviceId.take(12),
                        monoTrailing = true,
                        onClick = {
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                            cm.setPrimaryClip(ClipData.newPlainText("Ferry Device ID", state.deviceId))
                            onToast(FerryToast(FerryToast.Kind.SUCCESS, "Device ID copied"))
                        }
                    )
                }
                Spacer(Modifier.height(6.dp))
                Text(state.policy.summary, color = FerryColors.Sub, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 4.dp))
            }

            // Section: Fleet (Long-Term Auto-Accept)
            item {
                SectionHeader("Fleet (Auto-Accept)")
                Spacer(Modifier.height(8.dp))
                SettingsCard {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(14.dp)
                    ) {
                        Icon(
                            if (fleetKey != null) Icons.Rounded.VerifiedUser else Icons.Rounded.Shield,
                            contentDescription = null,
                            tint = if (fleetKey != null) FerryColors.Lime else FerryColors.Sub,
                            modifier = Modifier.size(24.dp)
                        )
                        Spacer(Modifier.width(12.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = if (fleetKey != null) app.store.effectiveFleetName else "Not in a Fleet Yet",
                                color = FerryColors.Ink,
                                fontWeight = FontWeight.SemiBold,
                                fontSize = 15.sp
                            )
                            Text(
                                text = if (fleetKey != null) {
                                    "Fleet ${fleetKey.fleetId.take(12)} · Auto-accept enabled"
                                } else {
                                    "Join a visible Fleet on Send tab, or create one below"
                                },
                                color = FerryColors.Sub,
                                fontSize = 12.sp,
                                fontFamily = if (fleetKey != null) FontFamily.Monospace else FontFamily.Default
                            )
                        }
                    }
                    if (fleetKey == null) {
                        HorizontalDivider(color = FerryColors.Hairline)
                        SettingsRow(Icons.Rounded.AddCircleOutline, "Create a New Fleet") {
                            showCreateFleetSheet = true
                        }
                    } else {
                        HorizontalDivider(color = FerryColors.Hairline)
                        SettingsRow(Icons.Rounded.Edit, "Fleet Name", trailing = app.store.effectiveFleetName) {
                            showRenameFleetDialog = true
                        }
                        HorizontalDivider(color = FerryColors.Hairline)
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 14.dp, vertical = 10.dp)
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text("Fleet Visible on LAN & Tailscale", color = FerryColors.Ink, fontSize = 14.sp)
                                Text("Allow new devices to request to join", color = FerryColors.Sub, fontSize = 11.5.sp)
                            }
                            androidx.compose.material3.Switch(
                                checked = state.fleetVisible,
                                onCheckedChange = {
                                    app.store.setFleetVisible(it)
                                    app.refreshAdvertisement()
                                }
                            )
                        }
                        HorizontalDivider(color = FerryColors.Hairline)
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 14.dp, vertical = 10.dp)
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text("This Phone Can Approve Joins", color = FerryColors.Ink, fontSize = 14.sp)
                                Text("Prompt here when a new device requests to join", color = FerryColors.Sub, fontSize = 11.5.sp)
                            }
                            androidx.compose.material3.Switch(
                                checked = state.canApproveJoins,
                                onCheckedChange = {
                                    app.store.setCanApproveJoins(it)
                                    app.refreshAdvertisement()
                                }
                            )
                        }
                    }
                    HorizontalDivider(color = FerryColors.Hairline)
                    SettingsRow(Icons.Rounded.QrCodeScanner, "Scan Fleet QR", onClick = onScanQr)
                    HorizontalDivider(color = FerryColors.Hairline)
                    SettingsRow(Icons.Rounded.Pin, "Join via 6-Digit PIN", onClick = onOpenPin)
                    if (fleetKey != null) {
                        HorizontalDivider(color = FerryColors.Hairline)
                        SettingsRow(Icons.Rounded.QrCode, "Add to Fleet (QR & PIN)") {
                            app.server.openInvite(minutes = 5)
                            showInviteSheet = true
                        }
                    }
                    HorizontalDivider(color = FerryColors.Hairline)
                    SettingsRow(Icons.Rounded.Key, "Paste Invite Link") { showTokenDialog = true }
                    if (fleetKey != null) {
                        HorizontalDivider(color = FerryColors.Hairline)
                        SettingsRow(
                            icon = Icons.Rounded.Delete,
                            title = "Leave / Reset Fleet",
                            tint = FerryColors.Coral,
                            onClick = { showResetConfirm = true }
                        )
                    }
                }
            }

            // Section: Saved & Tailscale Hosts
            item {
                SectionHeader("Saved & Tailscale Hosts")
                Spacer(Modifier.height(8.dp))
                SettingsCard {
                    if (state.manualHosts.isEmpty()) {
                        SettingsRow(Icons.Rounded.AddCircleOutline, "Add Tailscale or LAN IP") {
                            showAddHost = true
                        }
                    } else {
                        state.manualHosts.forEachIndexed { idx, host ->
                            val ipPart = host.substringBefore(':')
                            val isTs = FerryValidation.isTailscaleIp(ipPart)
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 14.dp, vertical = 10.dp)
                            ) {
                                Icon(
                                    Icons.Rounded.Wifi,
                                    contentDescription = null,
                                    tint = if (isTs) FerryColors.Cyan else FerryColors.Lime,
                                    modifier = Modifier.size(18.dp)
                                )
                                Spacer(Modifier.width(12.dp))
                                Text(
                                    text = host,
                                    color = FerryColors.Ink,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 14.sp,
                                    modifier = Modifier.weight(1f)
                                )
                                IconButton(
                                    onClick = {
                                        app.store.removeManualHost(host)
                                        app.discovery.refresh()
                                    },
                                    modifier = Modifier.size(30.dp)
                                ) {
                                    Icon(Icons.Rounded.Delete, contentDescription = "Remove", tint = FerryColors.Sub, modifier = Modifier.size(18.dp))
                                }
                            }
                            if (idx < state.manualHosts.lastIndex) {
                                HorizontalDivider(color = FerryColors.Hairline)
                            }
                        }
                        HorizontalDivider(color = FerryColors.Hairline)
                        SettingsRow(Icons.Rounded.AddCircleOutline, "Add Another Host") {
                            showAddHost = true
                        }
                    }
                }
            }

            // Section: App Updates
            item {
                SectionHeader("App Updates")
                Spacer(Modifier.height(8.dp))
                SettingsCard {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(enabled = !checkingUpdate) {
                                checkingUpdate = true
                                scope.launch {
                                    val info = app.checkUpdatesNow()
                                    checkingUpdate = false
                                    if (info != null) {
                                        onToast(FerryToast(FerryToast.Kind.SUCCESS, "Update ${info.versionName} available"))
                                    } else {
                                        onToast(FerryToast(FerryToast.Kind.INFO, "Ferry v${BuildConfig.VERSION_NAME} is up to date"))
                                    }
                                }
                            }
                            .padding(horizontal = 14.dp, vertical = 14.dp)
                    ) {
                        Icon(Icons.Rounded.SystemUpdate, contentDescription = null, tint = FerryColors.Lime, modifier = Modifier.size(20.dp))
                        Spacer(Modifier.width(12.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text("Check for Updates", color = FerryColors.Ink, fontSize = 14.5.sp)
                            Text(
                                text = "Installed v${BuildConfig.VERSION_NAME} · GitHub Releases (xorvo/ferry)",
                                color = FerryColors.Sub,
                                fontSize = 12.sp
                            )
                        }
                        if (checkingUpdate) {
                            CircularProgressIndicator(color = FerryColors.Lime, strokeWidth = 2.dp, modifier = Modifier.size(18.dp))
                        }
                    }
                    HorizontalDivider(color = FerryColors.Hairline)
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { showCrashLog = true }
                            .padding(horizontal = 14.dp, vertical = 14.dp)
                    ) {
                        Icon(
                            Icons.Rounded.BugReport,
                            contentDescription = null,
                            tint = if (recentCrashes > 0) FerryColors.Amber else FerryColors.Sub,
                            modifier = Modifier.size(20.dp)
                        )
                        Spacer(Modifier.width(12.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text("Crash & Exit Diagnostics", color = FerryColors.Ink, fontSize = 14.5.sp)
                            Text(
                                text = if (recentCrashes > 0) {
                                    "$recentCrashes crash/ANR exit(s) recorded by Android in last 7d"
                                } else {
                                    "View Android exit history & captured stack traces"
                                },
                                color = if (recentCrashes > 0) FerryColors.Amber else FerryColors.Sub,
                                fontSize = 12.sp
                            )
                        }
                    }
                }
            }

            item { Spacer(Modifier.height(16.dp)) }
        }
    }

    if (showRenameDialog) {
        var draft by remember { mutableStateOf(state.deviceName) }
        AlertDialog(
            onDismissRequest = { showRenameDialog = false },
            containerColor = FerryColors.Surface,
            title = { Text("Rename This Phone", color = FerryColors.Ink) },
            text = {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    singleLine = true,
                    label = { Text("Device name") }
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    app.store.setDeviceName(draft)
                    app.refreshAdvertisement()
                    onToast(FerryToast(FerryToast.Kind.SUCCESS, "Renamed to ${app.store.deviceName}"))
                    showRenameDialog = false
                }) { Text("Save", color = FerryColors.Lime) }
            },
            dismissButton = {
                TextButton(onClick = { showRenameDialog = false }) { Text("Cancel") }
            }
        )
    }

    if (showTokenDialog) {
        var draft by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showTokenDialog = false },
            containerColor = FerryColors.Surface,
            title = { Text("Paste Invite Link", color = FerryColors.Ink) },
            text = {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    singleLine = true,
                    label = { Text("ferry://join?v=2&k=...") }
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    runCatching { FleetKey.fromToken(draft) }
                        .onSuccess { key ->
                            app.store.setFleetKey(key)
                            app.refreshAdvertisement()
                            app.discovery.refresh()
                            onToast(FerryToast(FerryToast.Kind.SUCCESS, "Joined Fleet"))
                        }
                        .onFailure { e ->
                            onToast(FerryToast(FerryToast.Kind.ERROR, e.message ?: "Invalid invite link"))
                        }
                    showTokenDialog = false
                }) { Text("Join Fleet", color = FerryColors.Lime) }
            },
            dismissButton = {
                TextButton(onClick = { showTokenDialog = false }) { Text("Cancel") }
            }
        )
    }

    if (showResetConfirm) {
        AlertDialog(
            onDismissRequest = { showResetConfirm = false },
            containerColor = FerryColors.Surface,
            title = { Text("Leave Fleet?", color = FerryColors.Ink) },
            text = {
                Text(
                    "This phone will no longer auto-accept transfers from your Fleet until you join again.",
                    color = FerryColors.Sub
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    app.store.setFleetKey(null)
                    app.refreshAdvertisement()
                    app.discovery.refresh()
                    onToast(FerryToast(FerryToast.Kind.INFO, "Left Fleet on this phone"))
                    showResetConfirm = false
                }) { Text("Leave", color = FerryColors.Coral) }
            },
            dismissButton = {
                TextButton(onClick = { showResetConfirm = false }) { Text("Cancel") }
            }
        )
    }

    if (showCrashLog) {
        var report by remember { mutableStateOf(FerryCrashLog.collectReport(context)) }
        AlertDialog(
            onDismissRequest = { showCrashLog = false },
            containerColor = FerryColors.Surface,
            title = { Text("Crash & Exit Diagnostics", color = FerryColors.Ink) },
            text = {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(340.dp)
                        .verticalScroll(rememberScrollState())
                ) {
                    Text(
                        text = report,
                        color = FerryColors.Sub,
                        fontFamily = FontFamily.Monospace,
                        fontSize = 11.sp,
                        lineHeight = 15.sp
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("Ferry Diagnostics", report))
                    onToast(FerryToast(FerryToast.Kind.SUCCESS, "Diagnostics copied to clipboard"))
                }) { Text("Copy", color = FerryColors.Lime) }
            },
            dismissButton = {
                Row {
                    TextButton(onClick = {
                        FerryCrashLog.clear(context)
                        report = FerryCrashLog.collectReport(context)
                    }) { Text("Clear", color = FerryColors.Sub) }
                    TextButton(onClick = { showCrashLog = false }) { Text("Close") }
                }
            }
        )
    }

    if (showInviteSheet) {
        InviteDeviceSheet(
            store = app.store,
            server = app.server,
            onCopied = { onToast(FerryToast(FerryToast.Kind.SUCCESS, it)) },
            onDismiss = {
                app.server.closeInvite()
                showInviteSheet = false
            }
        )
    }

    if (showAddHost) {
        AddHostSheet(
            store = app.store,
            discovery = app.discovery,
            onAdded = { onToast(FerryToast(FerryToast.Kind.SUCCESS, it)) },
            onDismiss = { showAddHost = false }
        )
    }

    if (showCreateFleetSheet) {
        CreateFleetSheet(
            defaultName = "${state.deviceName}'s Fleet",
            onCreate = { name, visible ->
                app.store.createFleet(name, visible)
                app.refreshAdvertisement()
                app.discovery.refresh()
                showCreateFleetSheet = false
                onToast(FerryToast(FerryToast.Kind.SUCCESS, "Created Fleet \"$name\""))
            },
            onDismiss = { showCreateFleetSheet = false }
        )
    }

    if (showRenameFleetDialog) {
        var draft by remember { mutableStateOf(app.store.effectiveFleetName) }
        AlertDialog(
            onDismissRequest = { showRenameFleetDialog = false },
            containerColor = FerryColors.Surface,
            title = { Text("Rename Fleet", color = FerryColors.Ink) },
            text = {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it.take(32) },
                    singleLine = true,
                    label = { Text("Fleet name") }
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    app.store.setFleetName(draft)
                    app.refreshAdvertisement()
                    onToast(FerryToast(FerryToast.Kind.SUCCESS, "Fleet renamed to \"${app.store.effectiveFleetName}\""))
                    showRenameFleetDialog = false
                }) { Text("Save", color = FerryColors.Lime) }
            },
            dismissButton = {
                TextButton(onClick = { showRenameFleetDialog = false }) { Text("Cancel") }
            }
        )
    }
}

@Composable
private fun SettingsCard(content: @Composable () -> Unit) {
    Surface(
        color = FerryColors.Surface,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, FerryColors.Hairline),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column { content() }
    }
}

@Composable
private fun SettingsRow(
    icon: ImageVector,
    title: String,
    trailing: String? = null,
    monoTrailing: Boolean = false,
    tint: Color = FerryColors.Lime,
    onClick: () -> Unit
) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 14.dp)
    ) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
        Spacer(Modifier.width(12.dp))
        Text(
            text = title,
            color = if (tint == FerryColors.Coral) FerryColors.Coral else FerryColors.Ink,
            fontSize = 14.5.sp,
            modifier = Modifier.weight(1f)
        )
        if (trailing != null) {
            Text(
                text = trailing,
                color = FerryColors.Sub,
                fontSize = 13.5.sp,
                fontFamily = if (monoTrailing) FontFamily.Monospace else FontFamily.Default
            )
        }
    }
}
