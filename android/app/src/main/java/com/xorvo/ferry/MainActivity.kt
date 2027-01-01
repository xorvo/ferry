package com.xorvo.ferry

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.MoveToInbox
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.core.content.ContextCompat
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import com.xorvo.ferry.core.FerryPeer
import com.xorvo.ferry.core.FerryReceiverService
import com.xorvo.ferry.core.FleetKey
import com.xorvo.ferry.core.OfferDecision
import com.xorvo.ferry.ui.DevicesTab
import com.xorvo.ferry.ui.FerryColors
import com.xorvo.ferry.ui.FerryStatusBarHost
import com.xorvo.ferry.ui.FerryTheme
import com.xorvo.ferry.ui.FerryToast
import com.xorvo.ferry.ui.IncomingJoinRequestSheet
import com.xorvo.ferry.ui.IncomingOfferSheet
import com.xorvo.ferry.ui.PinJoinSheet
import com.xorvo.ferry.ui.ReceiveTab
import com.xorvo.ferry.ui.SendTab

class MainActivity : ComponentActivity() {
    private val deepLinkState = mutableStateOf<String?>(null)
    private val requestedTab = mutableStateOf<Int?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleIncomingIntent(intent)

        val app = application as FerryApp
        FerryReceiverService.start(this)
        app.discovery.startBrowsing()

        setContent {
            FerryTheme {
                var selectedTab by remember { mutableIntStateOf(0) }
                var statusToast by remember { mutableStateOf<FerryToast?>(null) }
                var showPinSheet by remember { mutableStateOf(false) }
                var pinTargetPeer by remember { mutableStateOf<FerryPeer?>(null) }

                val pendingOffers by app.server.pendingOffers.collectAsState()
                val pendingJoins by app.server.pendingJoinRequests.collectAsState()
                val lastArrival by app.server.lastArrival.collectAsState()
                val availableUpdate by app.availableUpdate.collectAsState()
                var lastHandledArrivalId by remember { mutableStateOf(lastArrival?.id) }

                // Ask notification permission once on Android 13+
                val notifPermLauncher = rememberLauncherForActivityResult(
                    ActivityResultContracts.RequestPermission()
                ) {}
                LaunchedEffect(Unit) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.POST_NOTIFICATIONS)
                        != PackageManager.PERMISSION_GRANTED
                    ) {
                        notifPermLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                    }
                }

                // Handle deep links (ferry://join?v=2&k=...)
                val link = deepLinkState.value
                LaunchedEffect(link) {
                    if (link != null) {
                        deepLinkState.value = null
                        runCatching { FleetKey.fromToken(link) }
                            .onSuccess { key ->
                                app.store.setFleetKey(key)
                                app.refreshAdvertisement()
                                app.discovery.refresh()
                                statusToast = FerryToast(FerryToast.Kind.SUCCESS, "Joined Fleet")
                            }
                            .onFailure { e ->
                                statusToast = FerryToast(FerryToast.Kind.ERROR, e.message ?: "Invalid invite link")
                            }
                    }
                }

                val openTab = requestedTab.value
                LaunchedEffect(openTab) {
                    if (openTab != null) {
                        selectedTab = openTab
                        requestedTab.value = null
                    }
                }

                // Show non-blocking bottom pill when a new transfer arrives
                LaunchedEffect(lastArrival?.id) {
                    val rec = lastArrival ?: return@LaunchedEffect
                    if (rec.id == lastHandledArrivalId) return@LaunchedEffect
                    lastHandledArrivalId = rec.id
                    val msg = if (rec.kind == "text") {
                        "Copied text from ${rec.senderName}"
                    } else {
                        "Received ${rec.title} from ${rec.senderName}"
                    }
                    statusToast = FerryToast(
                        kind = FerryToast.Kind.INFO,
                        message = msg,
                        actionLabel = if (selectedTab == 1) null else "View",
                        onAction = if (selectedTab == 1) null else { { selectedTab = 1 } }
                    )
                }

                // QR Scanner via offline ZXing
                val qrLauncher = rememberLauncherForActivityResult(ScanContract()) { res ->
                    val raw = res.contents ?: return@rememberLauncherForActivityResult
                    runCatching { FleetKey.fromToken(raw) }
                        .onSuccess { key ->
                            app.store.setFleetKey(key)
                            app.refreshAdvertisement()
                            app.discovery.refresh()
                            statusToast = FerryToast(FerryToast.Kind.SUCCESS, "Joined Fleet")
                        }
                        .onFailure { e ->
                            statusToast = FerryToast(FerryToast.Kind.ERROR, e.message ?: "Not a Ferry QR code")
                        }
                }

                fun launchQrScanner() {
                    val opts = ScanOptions().apply {
                        setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                        setPrompt("Scan Ferry Fleet QR code")
                        setBeepEnabled(false)
                        setOrientationLocked(true)
                    }
                    qrLauncher.launch(opts)
                }

                Scaffold(
                    containerColor = FerryColors.Canvas,
                    snackbarHost = {
                        FerryStatusBarHost(
                            toast = statusToast,
                            onDismiss = { statusToast = null }
                        )
                    },
                    bottomBar = {
                        NavigationBar(containerColor = FerryColors.Surface) {
                            NavigationBarItem(
                                selected = selectedTab == 0,
                                onClick = { selectedTab = 0 },
                                icon = { Icon(Icons.AutoMirrored.Rounded.Send, contentDescription = "Send") },
                                label = { Text("Send") },
                                colors = navColors()
                            )
                            NavigationBarItem(
                                selected = selectedTab == 1,
                                onClick = { selectedTab = 1 },
                                icon = {
                                    BadgedBox(badge = {
                                        if (pendingOffers.isNotEmpty()) {
                                            Badge { Text("${pendingOffers.size}") }
                                        }
                                    }) {
                                        Icon(Icons.Rounded.MoveToInbox, contentDescription = "Receive")
                                    }
                                },
                                label = { Text("Receive") },
                                colors = navColors()
                            )
                            NavigationBarItem(
                                selected = selectedTab == 2,
                                onClick = { selectedTab = 2 },
                                icon = {
                                    BadgedBox(badge = {
                                        if (availableUpdate != null) {
                                            Badge()
                                        }
                                    }) {
                                        Icon(Icons.Rounded.Devices, contentDescription = "Devices")
                                    }
                                },
                                label = { Text("Devices") },
                                colors = navColors()
                            )
                        }
                    }
                ) { innerPadding ->
                    Box(modifier = Modifier.padding(innerPadding)) {
                        when (selectedTab) {
                            0 -> SendTab(
                                app = app,
                                onToast = { statusToast = it },
                                onOpenPairQr = ::launchQrScanner,
                                onOpenPairPin = { peer ->
                                    pinTargetPeer = peer
                                    showPinSheet = true
                                }
                            )
                            1 -> ReceiveTab(app = app, onToast = { statusToast = it })
                            else -> DevicesTab(
                                app = app,
                                onToast = { statusToast = it },
                                onScanQr = ::launchQrScanner,
                                onOpenPin = {
                                    pinTargetPeer = null
                                    showPinSheet = true
                                }
                            )
                        }
                    }
                }

                // Ask-mode incoming offer approval sheet
                pendingOffers.firstOrNull()?.let { offer ->
                    IncomingOfferSheet(
                        offer = offer,
                        onDecide = { decision ->
                            app.server.respondToOffer(offer.id, decision)
                            if (decision == OfferDecision.ACCEPT_AND_TRUST) {
                                app.refreshAdvertisement()
                                app.discovery.refresh()
                            }
                        }
                    )
                }

                // Fleet join approval sheet (when another device requests to join our Fleet)
                if (pendingOffers.isEmpty()) {
                    pendingJoins.firstOrNull()?.let { req ->
                        IncomingJoinRequestSheet(
                            req = req,
                            fleetName = app.store.effectiveFleetName,
                            onDecide = { approve ->
                                app.server.respondToJoinRequest(req.requestId, approve)
                                statusToast = FerryToast(
                                    if (approve) FerryToast.Kind.SUCCESS else FerryToast.Kind.INFO,
                                    if (approve) "Approved ${req.name} into ${app.store.effectiveFleetName}" else "Declined ${req.name}"
                                )
                            }
                        )
                    }
                }

                if (showPinSheet) {
                    PinJoinSheet(
                        store = app.store,
                        discovery = app.discovery,
                        preselectedPeer = pinTargetPeer,
                        onPaired = { msg ->
                            app.refreshAdvertisement()
                            statusToast = FerryToast(FerryToast.Kind.SUCCESS, msg)
                        },
                        onDismiss = { showPinSheet = false }
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        val app = application as FerryApp
        if (!app.server.isRunning.value) {
            FerryReceiverService.start(this)
        }
        app.server.refreshLocalIps()
        app.discovery.refresh()
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val data = intent.data?.toString()
        if (data != null && data.startsWith("ferry://join?")) {
            deepLinkState.value = data
        }
        val tab = intent.getIntExtra("open_tab", -1)
        if (tab in 0..2) {
            requestedTab.value = tab
        }
    }

    @androidx.compose.runtime.Composable
    private fun navColors() = NavigationBarItemDefaults.colors(
        selectedIconColor = FerryColors.Lime,
        selectedTextColor = FerryColors.Lime,
        indicatorColor = FerryColors.Lime.copy(alpha = 0.14f),
        unselectedIconColor = FerryColors.Sub,
        unselectedTextColor = FerryColors.Sub
    )
}
