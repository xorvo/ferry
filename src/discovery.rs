use crate::{
    client::ClientConn,
    crypto::{FleetKey, Identity},
    expiry,
    model::{CachedPeer, Config, DEFAULT_PORT, Destination, PeerCache, Policy, platform_name},
    protocol::{FleetPeerInfo, InfoResponse},
};
use anyhow::Result;
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    process::Command,
    time::{Duration, Instant},
};
#[cfg(target_os = "macos")]
use std::{
    process::{Child, Stdio},
    sync::Mutex,
};

pub const MDNS_SERVICE_TYPE: &str = "_ferry._tcp.local.";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ReachVia {
    Lan,
    Tailscale,
    Cached,
}

impl ReachVia {
    pub fn label(self) -> &'static str {
        match self {
            Self::Lan => "LAN",
            Self::Tailscale => "Tailscale",
            Self::Cached => "Saved",
        }
    }
}

#[derive(Debug, Clone)]
pub struct DiscoveredPeer {
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub addr: SocketAddr,
    pub via: ReachVia,
    pub fleet_verified: bool,
    pub fleet_id: Option<String>,
    pub fleet_name: Option<String>,
    pub fleet_visible: bool,
    pub can_approve_joins: bool,
    pub can_buffer: bool,
    pub ips: Vec<String>,
    pub policy: Policy,
    pub inviting: bool,
    pub online: bool,
    pub folders: Vec<String>,
    pub temporary: bool,
    pub default_dest: Destination,
}

impl DiscoveredPeer {
    pub fn options(&self) -> Vec<Destination> {
        let mut items: Vec<_> = self
            .folders
            .iter()
            .cloned()
            .map(Destination::Folder)
            .collect();
        if self.temporary {
            use crate::model::Lifetime::*;
            items.extend([Quarter, Hour, Day].map(Destination::Temporary));
        }
        items
    }
}

pub fn is_routable_peer_ipv4(v4: Ipv4Addr) -> bool {
    let oct = v4.octets();
    if v4.is_loopback()
        || v4.is_link_local()
        || (oct[0] == 192 && oct[1] == 0 && oct[2] == 0)
        || (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19))
        || v4 == Ipv4Addr::new(172, 17, 0, 1)
        || v4 == Ipv4Addr::new(192, 168, 122, 1)
    {
        return false;
    }
    v4.is_private() || is_tailscale_ip(IpAddr::V4(v4))
}

pub fn local_ipv4_addrs() -> Vec<Ipv4Addr> {
    const IGNORED_PREFIXES: &[&str] = &[
        "docker", "virbr", "br-", "veth", "cni", "flannel", "podman", "rmnet", "pdp_ip", "bridge",
        "awdl", "llw",
    ];
    let mut lan = Vec::new();
    let mut ts = Vec::new();
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            let name_lc = iface.name.to_ascii_lowercase();
            let ignored_lan = IGNORED_PREFIXES.iter().any(|p| name_lc.starts_with(p));
            if let IpAddr::V4(v4) = iface.ip() {
                if is_tailscale_ip(IpAddr::V4(v4)) {
                    if !ts.contains(&v4) {
                        ts.push(v4);
                    }
                } else if !ignored_lan && is_routable_peer_ipv4(v4) && !lan.contains(&v4) {
                    lan.push(v4);
                }
            }
        }
    }
    lan.sort();
    ts.sort();
    lan.extend(ts);
    lan
}

pub fn is_tailscale_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let oct = v4.octets();
            oct[0] == 100 && (64..=127).contains(&oct[1])
        }
        IpAddr::V6(_) => false,
    }
}

pub struct MdnsAdvParams<'a> {
    pub name: &'a str,
    pub fleet_id_prefix: Option<&'a str>,
    pub fleet_name: Option<&'a str>,
    pub fleet_visible: bool,
    pub can_approve_joins: bool,
    pub can_buffer: bool,
    pub policy: Policy,
    pub inviting: bool,
}

enum MdnsBackend {
    #[cfg(target_os = "macos")]
    MacDnsSd(Mutex<Option<Child>>),
    MdnsSd {
        daemon: ServiceDaemon,
        fullname: String,
        host: String,
    },
}

pub struct MdnsAdvertiser {
    backend: MdnsBackend,
    instance: String,
    port: u16,
    device_id: String,
}

impl MdnsAdvertiser {
    fn build_props(&self, p: &MdnsAdvParams<'_>) -> HashMap<String, String> {
        let mut props = HashMap::new();
        props.insert("v".into(), "2".into());
        props.insert("id".into(), self.device_id.clone());
        props.insert("name".into(), p.name.to_owned());
        props.insert("platform".into(), platform_name().to_owned());
        props.insert("p".into(), p.policy.wire_name().to_owned());
        if let Some(ts_ip) = local_ipv4_addrs()
            .into_iter()
            .find(|ip| is_tailscale_ip(IpAddr::V4(*ip)))
        {
            props.insert("ts".into(), ts_ip.to_string());
        }
        if let Some(fid) = p.fleet_id_prefix
            && p.fleet_visible
        {
            props.insert("fleet".into(), fid.to_owned());
            if let Some(fname) = p.fleet_name {
                props.insert("fn".into(), fname.to_owned());
            }
            if p.can_approve_joins {
                props.insert("ap".into(), "1".into());
            }
            if p.can_buffer {
                props.insert("hub".into(), "1".into());
            }
        }
        if p.inviting {
            props.insert("inv".into(), "1".into());
        }
        props
    }

    #[cfg(target_os = "macos")]
    fn spawn_dns_sd(instance: &str, port: u16, props: &HashMap<String, String>) -> Result<Child> {
        let mut cmd = Command::new("/usr/bin/dns-sd");
        cmd.arg("-R")
            .arg(instance)
            .arg("_ferry._tcp")
            .arg("local.")
            .arg(port.to_string());
        let mut keys: Vec<&String> = props.keys().collect();
        keys.sort();
        for k in keys {
            if let Some(v) = props.get(k) {
                cmd.arg(format!("{k}={v}"));
            }
        }
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        Ok(cmd.spawn()?)
    }

    pub fn start(device_id: &str, port: u16, params: &MdnsAdvParams<'_>) -> Result<Self> {
        let safe_name: String = params
            .name
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
            .take(20)
            .collect();
        let short_id = &device_id[..device_id.len().min(6)];
        let instance = if safe_name.is_empty() {
            format!("ferry-{short_id}")
        } else {
            format!("{safe_name}-{short_id}")
        };

        #[cfg(target_os = "macos")]
        {
            let adv = Self {
                backend: MdnsBackend::MacDnsSd(Mutex::new(None)),
                instance: instance.clone(),
                port,
                device_id: device_id.to_owned(),
            };
            let props = adv.build_props(params);
            if let Ok(child) = Self::spawn_dns_sd(&instance, port, &props) {
                if let MdnsBackend::MacDnsSd(ref slot) = adv.backend
                    && let Ok(mut guard) = slot.lock()
                {
                    *guard = Some(child);
                }
                return Ok(adv);
            }
        }

        let daemon = ServiceDaemon::new()?;
        let host = format!("{instance}.local.");
        let ips: Vec<IpAddr> = local_ipv4_addrs()
            .into_iter()
            .filter(|ip| !is_tailscale_ip(IpAddr::V4(*ip)))
            .map(IpAddr::V4)
            .collect();
        let mut adv = Self {
            backend: MdnsBackend::MdnsSd {
                daemon,
                fullname: String::new(),
                host: host.clone(),
            },
            instance: instance.clone(),
            port,
            device_id: device_id.to_owned(),
        };
        let props = adv.build_props(params);
        let info = ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            &instance,
            &host,
            ips.as_slice(),
            port,
            Some(props),
        )?;
        let fullname = info.get_fullname().to_owned();
        match &mut adv.backend {
            MdnsBackend::MdnsSd {
                daemon,
                fullname: fn_slot,
                ..
            } => {
                daemon.register(info)?;
                *fn_slot = fullname;
            }
            #[cfg(target_os = "macos")]
            MdnsBackend::MacDnsSd(_) => {}
        }
        Ok(adv)
    }

    pub fn update(&self, params: &MdnsAdvParams<'_>) {
        let props = self.build_props(params);
        match &self.backend {
            #[cfg(target_os = "macos")]
            MdnsBackend::MacDnsSd(slot) => {
                if let Ok(mut guard) = slot.lock() {
                    if let Some(mut old) = guard.take() {
                        let _ = old.kill();
                        let _ = old.wait();
                    }
                    if let Ok(child) = Self::spawn_dns_sd(&self.instance, self.port, &props) {
                        *guard = Some(child);
                    }
                }
            }
            MdnsBackend::MdnsSd { daemon, host, .. } => {
                let ips: Vec<IpAddr> = local_ipv4_addrs()
                    .into_iter()
                    .filter(|ip| !is_tailscale_ip(IpAddr::V4(*ip)))
                    .map(IpAddr::V4)
                    .collect();
                if let Ok(info) = ServiceInfo::new(
                    MDNS_SERVICE_TYPE,
                    &self.instance,
                    host,
                    ips.as_slice(),
                    self.port,
                    Some(props),
                ) {
                    let _ = daemon.register(info);
                }
            }
        }
    }

    pub fn stop(self) {
        match self.backend {
            #[cfg(target_os = "macos")]
            MdnsBackend::MacDnsSd(slot) => {
                if let Ok(mut guard) = slot.lock()
                    && let Some(mut child) = guard.take()
                {
                    let _ = child.kill();
                    let _ = child.wait();
                }
            }
            MdnsBackend::MdnsSd {
                daemon, fullname, ..
            } => {
                let _ = daemon.unregister(&fullname);
                let _ = daemon.shutdown();
            }
        }
    }
}

pub fn tailscale_peer_ips() -> Vec<Ipv4Addr> {
    let Ok(out) = Command::new("tailscale")
        .args(["status", "--json"])
        .output()
    else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    let Ok(json) = serde_json::from_slice::<serde_json::Value>(&out.stdout) else {
        return Vec::new();
    };
    let mut ips = Vec::new();
    if let Some(peers) = json.get("Peer").and_then(|p| p.as_object()) {
        for peer in peers.values() {
            let online = peer
                .get("Online")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if !online {
                continue;
            }
            if let Some(arr) = peer.get("TailscaleIPs").and_then(|v| v.as_array()) {
                for item in arr {
                    if let Some(s) = item.as_str()
                        && let Ok(v4) = s.parse::<Ipv4Addr>()
                    {
                        ips.push(v4);
                        break;
                    }
                }
            }
        }
    }
    ips
}

fn browse_mdns_blocking(window: Duration) -> Vec<SocketAddr> {
    let Ok(mdns) = ServiceDaemon::new() else {
        return Vec::new();
    };
    let Ok(rx) = mdns.browse(MDNS_SERVICE_TYPE) else {
        let _ = mdns.shutdown();
        return Vec::new();
    };
    let mut addrs = Vec::new();
    let deadline = Instant::now() + window;
    while Instant::now() < deadline {
        let remain = deadline.saturating_duration_since(Instant::now());
        match rx.recv_timeout(remain.min(Duration::from_millis(80))) {
            Ok(ServiceEvent::ServiceResolved(info)) => {
                let port = info.get_port();
                for ip in info.get_addresses_v4() {
                    let sa = SocketAddr::new(IpAddr::V4(*ip), port);
                    if !addrs.contains(&sa) {
                        addrs.push(sa);
                    }
                }
                if let Some(ts_str) = info.get_property_val_str("ts")
                    && let Ok(ts_ip) = ts_str.parse::<Ipv4Addr>()
                {
                    let sa = SocketAddr::new(IpAddr::V4(ts_ip), port);
                    if !addrs.contains(&sa) {
                        addrs.push(sa);
                    }
                }
            }
            Ok(_) => {}
            Err(_) => {}
        }
    }
    let _ = mdns.shutdown();
    addrs
}

pub async fn discover_peers(
    identity: &Identity,
    cfg: &Config,
    mdns_window: Duration,
    include_offline_cached: bool,
) -> Result<Vec<DiscoveredPeer>> {
    let fleet_key = cfg
        .fleet_key
        .as_deref()
        .and_then(|h| FleetKey::from_hex(h).ok());

    let mdns_task = tokio::task::spawn_blocking(move || browse_mdns_blocking(mdns_window));
    let ts_task = tokio::task::spawn_blocking(tailscale_peer_ips);
    let cache = PeerCache::read().unwrap_or_default();

    let (mdns_addrs, ts_ips) = tokio::join!(mdns_task, ts_task);
    let mdns_addrs = mdns_addrs.unwrap_or_default();
    let ts_ips = ts_ips.unwrap_or_default();

    let mut candidates: Vec<(SocketAddr, ReachVia)> = Vec::new();
    let mut seen_addrs: HashSet<SocketAddr> = HashSet::new();

    for sa in mdns_addrs {
        if seen_addrs.insert(sa) {
            let via = if is_tailscale_ip(sa.ip()) {
                ReachVia::Tailscale
            } else {
                ReachVia::Lan
            };
            candidates.push((sa, via));
        }
    }

    for peer in cache.peers.values() {
        for &sa in &peer.addrs {
            if seen_addrs.insert(sa) {
                let via = if is_tailscale_ip(sa.ip()) {
                    ReachVia::Tailscale
                } else if matches!(sa.ip(), IpAddr::V4(v4) if v4.is_private()) {
                    ReachVia::Lan
                } else {
                    ReachVia::Cached
                };
                candidates.push((sa, via));
            }
        }
    }

    for ip in ts_ips {
        let sa = SocketAddr::new(IpAddr::V4(ip), DEFAULT_PORT);
        if seen_addrs.insert(sa) {
            candidates.push((sa, ReachVia::Tailscale));
        }
    }

    let mut handles = Vec::with_capacity(candidates.len());
    for (addr, via) in candidates {
        let my_id = identity.device_id.clone();
        let fk = fleet_key.clone();
        handles.push(tokio::spawn(async move {
            let res = probe_one(addr, &my_id, fk).await;
            res.map(|(info, verified)| (addr, via, info, verified))
        }));
    }

    let mut by_device: BTreeMap<String, DiscoveredPeer> = BTreeMap::new();
    for h in handles {
        let Ok(Ok((addr, via, info, verified))) = h.await else {
            continue;
        };
        if info.device_id == identity.device_id {
            continue;
        }
        let default_dest = cfg.default_for(&info.device_id, &info.name);
        let peer = DiscoveredPeer {
            device_id: info.device_id.clone(),
            name: info.name.clone(),
            platform: info.platform.clone(),
            addr,
            via,
            fleet_verified: verified,
            fleet_id: info.fleet_id.clone(),
            fleet_name: info.fleet_name.clone(),
            fleet_visible: info.fleet_visible,
            can_approve_joins: info.can_approve_joins,
            can_buffer: info.can_buffer,
            ips: info.ips.clone(),
            policy: info.policy,
            inviting: info.inviting,
            online: true,
            folders: info.folders.clone(),
            temporary: info.temporary,
            default_dest,
        };
        if verified {
            let mut cached_addrs = vec![addr];
            for ip_str in &info.ips {
                if let Ok(ip) = ip_str.parse::<Ipv4Addr>() {
                    let sa = SocketAddr::new(IpAddr::V4(ip), addr.port());
                    if !cached_addrs.contains(&sa) {
                        cached_addrs.push(sa);
                    }
                }
            }
            let _ = PeerCache::upsert(CachedPeer {
                device_id: info.device_id.clone(),
                name: info.name.clone(),
                platform: info.platform.clone(),
                addrs: cached_addrs,
                last_seen: expiry::now().unwrap_or(0),
                folders: info.folders.clone(),
                temporary: info.temporary,
            });
        }
        match by_device.get(&peer.device_id) {
            Some(existing) if existing.via <= peer.via => {}
            _ => {
                by_device.insert(peer.device_id.clone(), peer);
            }
        }
    }

    let mut cache = PeerCache::read().unwrap_or_default();

    // Bidirectional Fleet directory sync with verified online Fleet peers so every
    // device in the Fleet shares its LAN + Tailscale endpoints and learns about all others.
    if let Some(ref fk) = fleet_key {
        let verified_addrs: Vec<SocketAddr> = by_device
            .values()
            .filter(|p| p.fleet_verified && p.online)
            .map(|p| p.addr)
            .collect();
        if !verified_addrs.is_empty() {
            let mut outgoing = Vec::new();
            let self_eps: Vec<String> = local_ipv4_addrs()
                .into_iter()
                .map(|ip| format!("{ip}:{DEFAULT_PORT}"))
                .collect();
            if !self_eps.is_empty() {
                outgoing.push(FleetPeerInfo {
                    device_id: identity.device_id.clone(),
                    name: cfg.name.clone(),
                    platform: platform_name().to_owned(),
                    endpoints: self_eps,
                });
            }
            for cp in cache.peers.values() {
                if cp.device_id == identity.device_id {
                    continue;
                }
                outgoing.push(FleetPeerInfo {
                    device_id: cp.device_id.clone(),
                    name: cp.name.clone(),
                    platform: cp.platform.clone(),
                    endpoints: cp.addrs.iter().map(|a| a.to_string()).collect(),
                });
            }
            if let Some(&hub_addr) = verified_addrs.first()
                && let Ok(Ok(resp)) = tokio::time::timeout(Duration::from_secs(3), async {
                    let mut conn = ClientConn::connect(
                        hub_addr,
                        identity.device_id.clone(),
                        Some(fk.clone()),
                        Duration::from_secs(2),
                    )
                    .await?;
                    conn.sync_fleet_peers(outgoing).await
                })
                .await
            {
                let now = expiry::now().unwrap_or(0);
                let _ = PeerCache::merge_fleet_peers(&identity.device_id, &resp.peers, now, None);
                cache = PeerCache::read().unwrap_or_default();
            }
        }
    }

    if include_offline_cached {
        for (id, cached) in cache.peers {
            if id == identity.device_id || by_device.contains_key(&id) {
                continue;
            }
            if let Some(&addr) = cached.addrs.first() {
                let default_dest = cfg.default_for(&cached.device_id, &cached.name);
                by_device.insert(
                    id,
                    DiscoveredPeer {
                        device_id: cached.device_id,
                        name: cached.name,
                        platform: cached.platform,
                        addr,
                        via: ReachVia::Cached,
                        fleet_verified: true,
                        fleet_id: None,
                        fleet_name: None,
                        fleet_visible: false,
                        can_approve_joins: false,
                        can_buffer: false,
                        ips: cached.addrs.iter().map(|a| a.ip().to_string()).collect(),
                        policy: Policy::FleetOnly,
                        inviting: false,
                        online: false,
                        folders: if cached.folders.is_empty() {
                            vec!["Inbox".into()]
                        } else {
                            cached.folders
                        },
                        temporary: cached.temporary,
                        default_dest,
                    },
                );
            }
        }
    }

    let mut peers: Vec<_> = by_device.into_values().collect();
    peers.sort_by(|a, b| {
        b.online
            .cmp(&a.online)
            .then_with(|| b.fleet_verified.cmp(&a.fleet_verified))
            .then_with(|| a.via.cmp(&b.via))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(peers)
}

pub async fn probe_one(
    addr: SocketAddr,
    my_device_id: &str,
    fleet_key: Option<FleetKey>,
) -> Result<(InfoResponse, bool)> {
    tokio::time::timeout(Duration::from_millis(2000), async {
        let mut conn = ClientConn::connect(
            addr,
            my_device_id.to_owned(),
            fleet_key,
            Duration::from_millis(1200),
        )
        .await?;
        conn.get_info().await
    })
    .await
    .map_err(|_| anyhow::anyhow!("Probe timed out for {addr}"))?
}
