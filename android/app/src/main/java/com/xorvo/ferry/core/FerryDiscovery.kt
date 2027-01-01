package com.xorvo.ferry.core

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.net.Inet4Address
import java.util.concurrent.ConcurrentHashMap

/**
 * Discovers Ferry peers via Android NSD (_ferry._tcp.) on LAN plus cached and manual
 * Tailscale endpoints, and advertises this Android device over mDNS while receiving.
 */
class FerryDiscovery(
    private val context: Context,
    private val store: FerryStore
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val nsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifiManager = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

    private val _peers = MutableStateFlow<List<FerryPeer>>(emptyList())
    val peers: StateFlow<List<FerryPeer>> = _peers.asStateFlow()

    private val _isScanning = MutableStateFlow(false)
    val isScanning: StateFlow<Boolean> = _isScanning.asStateFlow()

    private val nsdEndpoints = ConcurrentHashMap<String, Triple<String, Int, ReachVia>>()
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var probeJob: Job? = null
    private var debounceJob: Job? = null

    fun startBrowsing() {
        stopBrowsing()
        acquireMulticastLock()
        _isScanning.value = true

        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {}
            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.contains("_ferry._tcp")) return
                resolveService(serviceInfo)
            }
            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                if (nsdEndpoints.remove(serviceInfo.serviceName) != null) {
                    scheduleDebouncedRefresh()
                }
            }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                runCatching { nsdManager.stopServiceDiscovery(this) }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                runCatching { nsdManager.stopServiceDiscovery(this) }
            }
        }
        discoveryListener = listener
        runCatching {
            nsdManager.discoverServices(FerryConstants.NSD_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        }
        refresh()
    }

    fun stopBrowsing() {
        discoveryListener?.let { l -> runCatching { nsdManager.stopServiceDiscovery(l) } }
        discoveryListener = null
        debounceJob?.cancel()
        probeJob?.cancel()
        nsdEndpoints.clear()
        _isScanning.value = false
    }

    fun registerAdvertisement(port: Int, inviting: Boolean) {
        unregisterAdvertisement()
        acquireMulticastLock()
        val cleanName = store.deviceName
            .map { if (it.isLetterOrDigit() || it == '-') it else '-' }
            .joinToString("")
            .trim('-')
            .take(24)
            .ifEmpty { "android" }
        val serviceName = "$cleanName-${store.deviceId.take(6)}"

        val info = NsdServiceInfo().apply {
            this.serviceName = serviceName
            this.serviceType = FerryConstants.NSD_SERVICE_TYPE
            this.port = port
            setAttribute("v", FerryConstants.PROTOCOL_VERSION.toString())
            setAttribute("id", store.deviceId)
            setAttribute("name", store.deviceName)
            setAttribute("platform", "android")
            setAttribute("policy", store.policy.wireValue)
            store.fleetKey?.fleetIdPrefix?.let { setAttribute("fleet", it) }
            if (inviting) setAttribute("inv", "1")
        }

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {}
            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {}
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
        }
        registrationListener = listener
        runCatching {
            nsdManager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    fun unregisterAdvertisement() {
        registrationListener?.let { l -> runCatching { nsdManager.unregisterService(l) } }
        registrationListener = null
    }

    @Suppress("DEPRECATION")
    private fun resolveService(serviceInfo: NsdServiceInfo) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val cb = object : NsdManager.ServiceInfoCallback {
                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {}
                override fun onServiceUpdated(updated: NsdServiceInfo) {
                    val hostAddr = updated.hostAddresses.firstOrNull { it is Inet4Address }
                        ?: updated.hostAddresses.firstOrNull()
                    val host = hostAddr?.hostAddress?.substringBefore('%') ?: return
                    val port = updated.port
                    if (port > 0) {
                        val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
                        nsdEndpoints[updated.serviceName] = Triple(host, port, via)
                        scheduleDebouncedRefresh()
                    }
                    runCatching { nsdManager.unregisterServiceInfoCallback(this) }
                }
                override fun onServiceLost() {}
                override fun onServiceInfoCallbackUnregistered() {}
            }
            runCatching {
                nsdManager.registerServiceInfoCallback(serviceInfo, { it.run() }, cb)
            }
        } else {
            runCatching {
                nsdManager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {}
                    override fun onServiceResolved(resolved: NsdServiceInfo) {
                        val host = resolved.host?.hostAddress?.substringBefore('%') ?: return
                        val port = resolved.port
                        if (port > 0) {
                            val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
                            nsdEndpoints[resolved.serviceName] = Triple(host, port, via)
                            scheduleDebouncedRefresh()
                        }
                    }
                })
            }
        }
    }

    private fun scheduleDebouncedRefresh() {
        debounceJob?.cancel()
        debounceJob = scope.launch {
            delay(160L)
            refresh()
        }
    }

    fun refresh() {
        probeJob?.cancel()
        _isScanning.value = true
        probeJob = scope.launch {
            try {
                probeAllCandidates()
            } finally {
                _isScanning.value = false
            }
        }
    }

    suspend fun probeAddress(raw: String): FerryPeer? {
        val (host, port) = parseHostPort(raw.trim()) ?: return null
        val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
        val client = FerryClient(host, port, store.deviceId, store.fleetKey, timeoutSec = 2L)
        val (info, verified, _) = runCatching { client.getInfo() }.getOrNull() ?: return null
        if (info.deviceId == store.deviceId) return null
        return FerryPeer(
            deviceId = info.deviceId,
            name = info.name,
            platform = info.platform,
            host = host,
            port = port,
            via = via,
            fleetVerified = verified,
            policy = info.policy,
            inviting = info.inviting,
            online = true,
            folders = info.folders,
            temporary = info.temporary
        )
    }

    private suspend fun probeAllCandidates() {
        val candidates = LinkedHashMap<String, Triple<String, Int, ReachVia>>()
        fun add(host: String, port: Int, via: ReachVia) {
            val key = "$host:$port"
            val existing = candidates[key]
            if (existing == null || via.priority < existing.third.priority) {
                candidates[key] = Triple(host, port, via)
            }
        }

        for (ep in nsdEndpoints.values) {
            add(ep.first, ep.second, ep.third)
        }
        for (cached in store.current.cachedPeers.values) {
            for (ep in cached.endpoints) {
                val (h, p) = parseHostPort(ep) ?: continue
                val via = when {
                    FerryValidation.isTailscaleIp(h) -> ReachVia.TAILSCALE
                    FerryValidation.isPrivateLanIp(h) -> ReachVia.LAN
                    else -> ReachVia.CACHED
                }
                add(h, p, via)
            }
        }
        for (ep in store.current.manualHosts) {
            val (h, p) = parseHostPort(ep) ?: continue
            val via = if (FerryValidation.isTailscaleIp(h)) ReachVia.TAILSCALE else ReachVia.LAN
            add(h, p, via)
        }

        val myId = store.deviceId
        val fk = store.fleetKey
        val probed = candidates.values.map { (host, port, via) ->
            scope.async {
                val client = FerryClient(host, port, myId, fk, timeoutSec = 2L)
                val res = runCatching { client.getInfo() }.getOrNull() ?: return@async null
                val (info, verified, _) = res
                if (info.deviceId == myId) return@async null
                FerryPeer(
                    deviceId = info.deviceId,
                    name = info.name,
                    platform = info.platform,
                    host = host,
                    port = port,
                    via = via,
                    fleetVerified = verified,
                    policy = info.policy,
                    inviting = info.inviting,
                    online = true,
                    folders = info.folders,
                    temporary = info.temporary
                )
            }
        }.awaitAll().filterNotNull()

        val byDevice = LinkedHashMap<String, FerryPeer>()
        for (peer in probed) {
            if (peer.fleetVerified) {
                store.upsertCachedPeer(
                    deviceId = peer.deviceId,
                    name = peer.name,
                    platform = peer.platform,
                    endpoint = "${peer.host}:${peer.port}",
                    folders = peer.folders,
                    temporary = peer.temporary
                )
            }
            val existing = byDevice[peer.deviceId]
            if (existing == null || peer.via.priority < existing.via.priority) {
                byDevice[peer.deviceId] = peer
            }
        }

        // Include offline cached fleet peers so user can see known devices
        for (cached in store.current.cachedPeers.values) {
            if (cached.deviceId == myId || byDevice.containsKey(cached.deviceId)) continue
            val first = cached.endpoints.firstOrNull() ?: continue
            val (h, p) = parseHostPort(first) ?: continue
            byDevice[cached.deviceId] = FerryPeer(
                deviceId = cached.deviceId,
                name = cached.name,
                platform = cached.platform,
                host = h,
                port = p,
                via = ReachVia.CACHED,
                fleetVerified = true,
                policy = FerryPolicy.ASK,
                inviting = false,
                online = false,
                folders = cached.folders.ifEmpty { listOf("Inbox") },
                temporary = cached.temporary
            )
        }

        val sorted = byDevice.values.sortedWith(
            compareByDescending<FerryPeer> { it.online }
                .thenByDescending { it.fleetVerified }
                .thenByDescending { it.canSend }
                .thenBy { it.via.priority }
                .thenBy { it.name.lowercase() }
        )
        _peers.value = sorted
    }

    private fun acquireMulticastLock() {
        if (multicastLock?.isHeld == true) return
        runCatching {
            multicastLock = wifiManager?.createMulticastLock("ferry-mdns")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    companion object {
        fun parseHostPort(raw: String): Pair<String, Int>? {
            if (raw.isEmpty()) return null
            val idx = raw.lastIndexOf(':')
            if (idx > 0) {
                val port = raw.substring(idx + 1).toIntOrNull()
                if (port != null && port in 1..65535) {
                    val host = raw.substring(0, idx).trim('[', ']')
                    return host to port
                }
            }
            return raw to FerryConstants.DEFAULT_PORT
        }
    }
}
