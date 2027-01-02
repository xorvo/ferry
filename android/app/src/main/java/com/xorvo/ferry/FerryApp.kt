package com.xorvo.ferry

import android.app.Application
import com.xorvo.ferry.core.AppUpdateInfo
import com.xorvo.ferry.core.FerryCrashLog
import com.xorvo.ferry.core.FerryDiscovery
import com.xorvo.ferry.core.FerryReceiverService
import com.xorvo.ferry.core.FerryServer
import com.xorvo.ferry.core.FerryStore
import com.xorvo.ferry.core.FerryUpdater
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

class FerryApp : Application() {
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    lateinit var store: FerryStore
        private set
    lateinit var discovery: FerryDiscovery
        private set
    lateinit var server: FerryServer
        private set

    private val _availableUpdate = MutableStateFlow<AppUpdateInfo?>(null)
    val availableUpdate: StateFlow<AppUpdateInfo?> = _availableUpdate.asStateFlow()

    override fun onCreate() {
        super.onCreate()
        FerryCrashLog.install(this)
        FerryReceiverService.ensureChannels(this)
        store = FerryStore(this)
        discovery = FerryDiscovery(this, store)
        server = FerryServer(
            context = this,
            store = store,
            onArrivalNotification = { rec ->
                FerryReceiverService.postArrivalNotification(this, rec)
            },
            onPendingOfferNotification = { offer ->
                FerryReceiverService.postPendingOfferNotification(this, offer)
            },
            onPendingJoinNotification = { joinReq ->
                FerryReceiverService.postPendingJoinNotification(this, joinReq, store.effectiveFleetName)
            }
        )
        server.onServiceStateChanged = {
            discovery.isLocalServerRunning = server.isRunning.value
            if (server.isRunning.value) {
                discovery.localServerPort = server.port.value
                discovery.registerAdvertisement(server.port.value, server.isInvitingNow())
            } else {
                discovery.unregisterAdvertisement()
            }
        }
        discovery.onHubsDiscovered = { hubs ->
            appScope.launch {
                server.pullPendingFromHubs(hubs)
            }
        }
        checkUpdatesSilently()
    }

    fun refreshAdvertisement() {
        if (server.isRunning.value) {
            discovery.registerAdvertisement(server.port.value, server.isInvitingNow())
        }
    }

    fun checkUpdatesSilently() {
        appScope.launch {
            runCatching { FerryUpdater.checkForUpdate() }
                .getOrNull()
                ?.let { _availableUpdate.value = it }
        }
    }

    suspend fun checkUpdatesNow(): AppUpdateInfo? {
        val info = runCatching { FerryUpdater.checkForUpdate() }.getOrNull()
        _availableUpdate.value = info
        return info
    }
}
