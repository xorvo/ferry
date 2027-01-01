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
import java.net.NetworkInterface
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Discovers Ferry peers and Fleets via Android NSD (_ferry._tcp.) on LAN plus Tailscale
 * TXT hints, Fleet peer directory sync, and cached/manual endpoints.
 * Explicitly binds private LAN probes to Wi-Fi SocketFactory so Tailscale Exit Nodes
 * never swallow local Wi-Fi connections.
 */
class FerryDiscovery(
    private val context: Context,
    private val store: FerryStore
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val nsdExecutor = Executors.newSingleThreadExecutor()
    private val nsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifiManager = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

    @Volatile
    var localServerPort: Int = FerryConstants.DEFAULT_PORT

    private val _peers = MutableStateFlow<List<FerryPeer>>(emptyList())
    val peers: StateFlow<List<FerryPeer>> = _peers.asStateFlow()

    private val _nearbyFleets = MutableStateFlow<List<DiscoveredFleet>>(emptyList())
    val nearbyFleets: StateFlow<List<DiscoveredFleet>> = _nearbyFleets.asStateFlow()

    private val _isScanning = MutableStateFlow(false)
    val isScanning: StateFlow<Boolean> = _isScanning.asStateFlow()

    // Keyed by "serviceName|host:port" so a single service can provide BOTH LAN and Tailscale IPs
    private val nsdEndpoints = ConcurrentHashMap<String, Triple<String, Int, ReachVia>>()
    private val activeInfoCallbacks = ConcurrentHashMap<String, Any>()
    private val legacyResolveQueue = ConcurrentLinkedQueue<NsdServiceInfo>()
    private val legacyResolving = AtomicBoolean(false)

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
                val prefix = "${serviceInfo.serviceName}|"
                var removed = false
                for (k in nsdEndpoints.keys.toList()) {
                    if (k.startsWith(prefix)) {
                        nsdEndpoints.remove(k)
                        removed = true
                    }
                }
                if (removed) scheduleDebouncedRefresh()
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
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            for ((_, cb) in activeInfoCallbacks) {
                runCatching {
                    nsdManager.unregisterServiceInfoCallback(cb as NsdManager.ServiceInfoCallback)
                }
            }
        }
        activeInfoCallbacks.clear()
        legacyResolveQueue.clear()
        legacyResolving.set(false)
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
            .take(20)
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
            setAttribute("p", store.policy.wireValue)
            localTailscaleIpv4()?.let { setAttribute("ts", it) }
            val fk = store.fleetKey
            if (fk != null && store.fleetVisible) {
                setAttribute("fleet", fk.fleetIdPrefix)
                setAttribute("fn", store.effectiveFleetName)
                if (store.canApproveJoins) {
                    setAttribute("ap", "1")
                }
            }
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
            val svcName = serviceInfo.serviceName
            if (activeInfoCallbacks.containsKey(svcName)) return
            val cb = object : NsdManager.ServiceInfoCallback {
                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                    activeInfoCallbacks.remove(svcName)
                }
                override fun onServiceUpdated(updated: NsdServiceInfo) {
                    val port = updated.port
                    if (port <= 0) return
                    var addedAny = false
                    for (addr in updated.hostAddresses) {
                        if (addr is Inet4Address) {
                            val host = addr.hostAddress?.substringBefore('%') ?: continue
                            val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
                            nsdEndpoints["$svcName|$host:$port"] = Triple(host, port, via)
                            addedAny = true
                        }
                    }
                    // Also pick up Tailscale IP advertised in mDNS TXT (`ts=100.x.y.z`)
                    updated.attributes["ts"]?.let { bytes ->
                        val tsHost = String(bytes, Charsets.UTF_8).trim()
                        if (FerryValidation.isTailscaleIp(tsHost)) {
                            nsdEndpoints["$svcName|$tsHost:$port"] = Triple(tsHost, port, ReachVia.TAILSCALE)
                            addedAny = true
                        }
                    }
                    if (addedAny) {
                        scheduleDebouncedRefresh()
                    }
                }
                override fun onServiceLost() {
                    activeInfoCallbacks.remove(svcName)
                }
                override fun onServiceInfoCallbackUnregistered() {
                    activeInfoCallbacks.remove(svcName)
                }
            }
            activeInfoCallbacks[svcName] = cb
            runCatching {
                nsdManager.registerServiceInfoCallback(serviceInfo, nsdExecutor, cb)
            }.onFailure {
                activeInfoCallbacks.remove(svcName)
            }
        } else {
            legacyResolveQueue.add(serviceInfo)
            drainLegacyResolveQueue()
        }
    }

    @Suppress("DEPRECATION")
    private fun drainLegacyResolveQueue() {
        if (!legacyResolving.compareAndSet(false, true)) return
        val next = legacyResolveQueue.poll()
        if (next == null) {
            legacyResolving.set(false)
            return
        }
        runCatching {
            nsdManager.resolveService(next, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                    legacyResolving.set(false)
                    drainLegacyResolveQueue()
                }
                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    val port = resolved.port
                    val svcName = resolved.serviceName
                    if (port > 0) {
                        val host = resolved.host?.hostAddress?.substringBefore('%')
                        if (!host.isNullOrEmpty()) {
                            val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
                            nsdEndpoints["$svcName|$host:$port"] = Triple(host, port, via)
                        }
                        resolved.attributes["ts"]?.let { bytes ->
                            val tsHost = String(bytes, Charsets.UTF_8).trim()
                            if (FerryValidation.isTailscaleIp(tsHost)) {
                                nsdEndpoints["$svcName|$tsHost:$port"] = Triple(tsHost, port, ReachVia.TAILSCALE)
                            }
                        }
                        scheduleDebouncedRefresh()
                    }
                    legacyResolving.set(false)
                    drainLegacyResolveQueue()
                }
            })
        }.onFailure {
            legacyResolving.set(false)
            drainLegacyResolveQueue()
        }
    }

    private fun scheduleDebouncedRefresh() {
        debounceJob?.cancel()
        debounceJob = scope.launch {
            delay(180L)
            refresh()
        }
    }

    fun refresh() {
        probeJob?.cancel()
        _isScanning.value = true
        probeJob = scope.launch {
            try {
                probeAllCandidates(allowDirectoryFollowUp = true)
            } finally {
                _isScanning.value = false
            }
        }
    }

    suspend fun probeAddress(raw: String): FerryPeer? {
        val (host, port) = parseHostPort(raw.trim()) ?: return null
        val via = if (FerryValidation.isTailscaleIp(host)) ReachVia.TAILSCALE else ReachVia.LAN
        val client = FerryClient(
            host = host,
            port = port,
            deviceId = store.deviceId,
            fleetKey = store.fleetKey,
            timeoutSec = 2L,
            socketFactory = FerryClient.socketFactoryForHost(context, host)
        )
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
            fleetId = info.fleetId,
            fleetName = info.fleetName,
            fleetVisible = info.fleetVisible,
            canApproveJoins = info.canApproveJoins,
            ips = info.ips,
            policy = info.policy,
            inviting = info.inviting,
            online = true,
            folders = info.folders,
            temporary = info.temporary
        )
    }

    private suspend fun probeAllCandidates(allowDirectoryFollowUp: Boolean) {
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
                val wifiSf = FerryClient.socketFactoryForHost(context, host)
                val primary = FerryClient(
                    host = host,
                    port = port,
                    deviceId = myId,
                    fleetKey = fk,
                    timeoutSec = 2L,
                    socketFactory = wifiSf
                )
                val res = runCatching { primary.getInfo() }.getOrNull() ?: if (wifiSf != null) {
                    // Fallback to system default routing if Wi-Fi bound socket was rejected by VPN policy
                    val fallback = FerryClient(
                        host = host,
                        port = port,
                        deviceId = myId,
                        fleetKey = fk,
                        timeoutSec = 2L,
                        socketFactory = null
                    )
                    runCatching { fallback.getInfo() }.getOrNull()
                } else {
                    null
                } ?: return@async null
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
                    fleetId = info.fleetId,
                    fleetName = info.fleetName,
                    fleetVisible = info.fleetVisible,
                    canApproveJoins = info.canApproveJoins,
                    ips = info.ips,
                    policy = info.policy,
                    inviting = info.inviting,
                    online = true,
                    folders = info.folders,
                    temporary = info.temporary
                )
            }
        }.awaitAll().filterNotNull()

        val byDevice = LinkedHashMap<String, FerryPeer>()
        var newlyDiscoveredFromDirectory = false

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
                for (extraIp in peer.ips) {
                    if (extraIp != peer.host) {
                        store.upsertCachedPeer(
                            deviceId = peer.deviceId,
                            name = peer.name,
                            platform = peer.platform,
                            endpoint = "$extraIp:${peer.port}",
                            folders = peer.folders,
                            temporary = peer.temporary
                        )
                    }
                }
            }
            val existing = byDevice[peer.deviceId]
            if (existing == null || peer.via.priority < existing.via.priority) {
                byDevice[peer.deviceId] = peer
            }
        }

        // Bidirectional Fleet peer directory sync (LAN + Tailscale IPs) so this phone
        // registers itself on the hub and learns about every other Fleet device (even if asleep).
        if (allowDirectoryFollowUp && fk != null) {
            val verifiedPeer = byDevice.values.firstOrNull { it.fleetVerified && it.online }
            if (verifiedPeer != null) {
                val beforeSnapshot = store.current.cachedPeers.flatMap { (id, p) ->
                    p.endpoints.map { "$id|$it" }
                }.toSet()
                val outgoing = buildList {
                    val selfEps = enumerateLocalLanAndTailscaleIps().map { "$it:$localServerPort" }
                    if (selfEps.isNotEmpty()) {
                        add(
                            FleetPeerInfo(
                                deviceId = myId,
                                name = store.deviceName,
                                platform = "android",
                                endpoints = selfEps
                            )
                        )
                    }
                    for (cp in store.current.cachedPeers.values) {
                        if (cp.deviceId == myId || cp.endpoints.isEmpty()) continue
                        add(
                            FleetPeerInfo(
                                deviceId = cp.deviceId,
                                name = cp.name,
                                platform = cp.platform,
                                endpoints = cp.endpoints
                            )
                        )
                    }
                }
                val dirClient = FerryClient(
                    host = verifiedPeer.host,
                    port = verifiedPeer.port,
                    deviceId = myId,
                    fleetKey = fk,
                    timeoutSec = 2L,
                    socketFactory = FerryClient.socketFactoryForHost(context, verifiedPeer.host)
                )
                runCatching { dirClient.syncFleetPeers(outgoing) }.getOrNull()?.let { dir ->
                    store.mergeFleetPeers(dir)
                    val afterSnapshot = store.current.cachedPeers.flatMap { (id, p) ->
                        p.endpoints.map { "$id|$it" }
                    }.toSet()
                    if ((afterSnapshot - beforeSnapshot).isNotEmpty()) {
                        newlyDiscoveredFromDirectory = true
                    }
                }
            }
        }

        if (newlyDiscoveredFromDirectory) {
            probeAllCandidates(allowDirectoryFollowUp = false)
            return
        }

        // Include offline cached fleet peers so user can see known fleet devices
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

        // Group visible nearby Fleets (excluding the fleet we already belong to)
        val myFleetId = fk?.fleetId
        val grouped = sorted
            .filter { it.online && !it.fleetVerified && it.fleetVisible && !it.fleetId.isNullOrBlank() && it.fleetId != myFleetId }
            .groupBy { it.fleetId!! }
            .map { (fid, members) ->
                val displayName = members.firstNotNullOfOrNull { it.fleetName?.takeIf { n -> n.isNotBlank() } }
                    ?: "Fleet ${fid.take(6)}"
                DiscoveredFleet(fleetId = fid, fleetName = displayName, peers = members)
            }
            .sortedByDescending { it.approvers.size }
        _nearbyFleets.value = grouped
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

    private fun localTailscaleIpv4(): String? =
        enumerateLocalLanAndTailscaleIps().firstOrNull { FerryValidation.isTailscaleIp(it) }

    companion object {
        private val IGNORED_IFACE_PREFIXES = listOf(
            "rmnet", "ccmni", "clat", "v4-", "dummy", "pdp_ip",
            "docker", "virbr", "br-", "veth", "cni", "flannel", "podman"
        )

        fun isRoutablePeerHost(host: String): Boolean {
            if (host.startsWith("127.") || host.startsWith("169.254.") ||
                host.startsWith("192.0.0.") || host.startsWith("198.18.") ||
                host == "172.17.0.1" || host == "192.168.122.1"
            ) {
                return false
            }
            return FerryValidation.isTailscaleIp(host) || FerryValidation.isPrivateLanIp(host)
        }

        fun enumerateLocalLanAndTailscaleIps(): List<String> = runCatching {
            val lan = mutableListOf<String>()
            val ts = mutableListOf<String>()
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val ifaceName = iface.name.lowercase()
                val ignoredForLan = IGNORED_IFACE_PREFIXES.any { ifaceName.startsWith(it) }
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr !is Inet4Address || addr.isLoopbackAddress) continue
                    val h = addr.hostAddress ?: continue
                    if (FerryValidation.isTailscaleIp(h)) {
                        if (h !in ts) ts.add(h)
                    } else if (!ignoredForLan && isRoutablePeerHost(h) && h !in lan) {
                        lan.add(h)
                    }
                }
            }
            lan.sorted() + ts.sorted()
        }.getOrDefault(emptyList())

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
