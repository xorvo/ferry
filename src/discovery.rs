use crate::{
    client::ClientConn,
    crypto::{FleetKey, Identity},
    expiry,
    model::{CachedPeer, Config, DEFAULT_PORT, Destination, PeerCache, Policy, platform_name},
    protocol::InfoResponse,
};
use anyhow::Result;
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    process::Command,
    time::{Duration, Instant},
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

pub fn local_ipv4_addrs() -> Vec<Ipv4Addr> {
    let mut out = Vec::new();
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            if let IpAddr::V4(v4) = iface.ip()
                && !v4.is_link_local()
                && !out.contains(&v4)
            {
                out.push(v4);
            }
        }
    }
    out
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

pub struct MdnsAdvertiser {
    daemon: ServiceDaemon,
    fullname: String,
    instance: String,
    host: String,
    port: u16,
    device_id: String,
}

impl MdnsAdvertiser {
    pub fn start(
        device_id: &str,
        name: &str,
        port: u16,
        fleet_id_prefix: Option<&str>,
        policy: Policy,
        inviting: bool,
    ) -> Result<Self> {
        let daemon = ServiceDaemon::new()?;
        let safe_name: String = name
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
        let host = format!("{instance}.local.");
        let ips: Vec<IpAddr> = local_ipv4_addrs()
            .into_iter()
            .filter(|ip| !is_tailscale_ip(IpAddr::V4(*ip)))
            .map(IpAddr::V4)
            .collect();
        let mut props = HashMap::new();
        props.insert("v".into(), "2".into());
        props.insert("id".into(), device_id.to_owned());
        props.insert("name".into(), name.to_owned());
        props.insert("platform".into(), platform_name().to_owned());
        props.insert("p".into(), policy.wire_name().to_owned());
        if let Some(fid) = fleet_id_prefix {
            props.insert("fleet".into(), fid.to_owned());
        }
        if inviting {
            props.insert("inv".into(), "1".into());
        }
        let info = ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            &instance,
            &host,
            ips.as_slice(),
            port,
            Some(props),
        )?;
        let fullname = info.get_fullname().to_owned();
        daemon.register(info)?;
        Ok(Self {
            daemon,
            fullname,
            instance,
            host,
            port,
            device_id: device_id.to_owned(),
        })
    }

    pub fn update(
        &self,
        name: &str,
        fleet_id_prefix: Option<&str>,
        policy: Policy,
        inviting: bool,
    ) {
        let ips: Vec<IpAddr> = local_ipv4_addrs()
            .into_iter()
            .filter(|ip| !is_tailscale_ip(IpAddr::V4(*ip)))
            .map(IpAddr::V4)
            .collect();
        let mut props = HashMap::new();
        props.insert("v".into(), "2".into());
        props.insert("id".into(), self.device_id.clone());
        props.insert("name".into(), name.to_owned());
        props.insert("platform".into(), platform_name().to_owned());
        props.insert("p".into(), policy.wire_name().to_owned());
        if let Some(fid) = fleet_id_prefix {
            props.insert("fleet".into(), fid.to_owned());
        }
        if inviting {
            props.insert("inv".into(), "1".into());
        }
        if let Ok(info) = ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            &self.instance,
            &self.host,
            ips.as_slice(),
            self.port,
            Some(props),
        ) {
            let _ = self.daemon.register(info);
        }
    }

    pub fn stop(self) {
        let _ = self.daemon.unregister(&self.fullname);
        let _ = self.daemon.shutdown();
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
            policy: info.policy,
            inviting: info.inviting,
            online: true,
            folders: info.folders.clone(),
            temporary: info.temporary,
            default_dest,
        };
        if verified {
            let _ = PeerCache::upsert(CachedPeer {
                device_id: info.device_id.clone(),
                name: info.name.clone(),
                platform: info.platform.clone(),
                addrs: vec![addr],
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
    let mut conn = ClientConn::connect(
        addr,
        my_device_id.to_owned(),
        fleet_key,
        Duration::from_millis(900),
    )
    .await?;
    conn.get_info().await
}
