use crate::{
    crypto::{FleetKey, Identity},
    desktop,
    discovery::{discover_peers, is_tailscale_ip, local_ipv4_addrs, tailscale_peer_ips},
    expiry,
    model::Config,
    protocol::{ControlRequest, ControlResponse},
    server,
};
use anyhow::Result;
use std::time::Duration;

pub async fn run() -> Result<()> {
    let identity = Identity::load_or_create()?;
    let cfg = Config::read()?;
    let fk = cfg
        .fleet_key
        .as_deref()
        .and_then(|h| FleetKey::from_hex(h).ok());

    println!("Ferry Doctor");
    println!(
        "  Device     : {} ({})",
        cfg.name,
        &identity.device_id[..12]
    );
    println!("  Cert FP    : {}…", &identity.cert_fp[..16]);
    println!("  Policy     : {}", cfg.policy.label());
    match fk {
        Some(ref k) => println!("  Fleet      : joined ({})", &k.fleet_id()[..12]),
        None => println!("  Fleet      : not initialized (run 'ferry init' or 'ferry join')"),
    }

    match server::send_control(ControlRequest::Ping).await {
        Ok(ControlResponse::Ok { port, .. }) => {
            println!("  Daemon     : running (port {port})");
        }
        _ => {
            let lock_active = expiry::active().unwrap_or(false);
            if lock_active {
                println!("  Daemon     : lock active, control socket unavailable");
            } else {
                println!(
                    "  Daemon     : stopped (run 'ferry daemon' or re-run install.sh to enable)"
                );
            }
        }
    }

    let ips = local_ipv4_addrs();
    let lan_ips: Vec<String> = ips
        .iter()
        .filter(|ip| !is_tailscale_ip(std::net::IpAddr::V4(**ip)))
        .map(ToString::to_string)
        .collect();
    let ts_self: Vec<String> = ips
        .iter()
        .filter(|ip| is_tailscale_ip(std::net::IpAddr::V4(**ip)))
        .map(ToString::to_string)
        .collect();
    println!(
        "  LAN IPs    : {}",
        if lan_ips.is_empty() {
            "none detected".into()
        } else {
            lan_ips.join(", ")
        }
    );
    let ts_peers = tailscale_peer_ips();
    println!(
        "  Tailscale  : {} ({} online peer(s))",
        if ts_self.is_empty() {
            "not active".into()
        } else {
            ts_self.join(", ")
        },
        ts_peers.len()
    );
    println!("  Clipboard  : {}", desktop::clipboard_status());

    let peers = discover_peers(&identity, &cfg, Duration::from_millis(800), true).await?;
    let online: Vec<_> = peers.iter().filter(|p| p.online).collect();
    println!(
        "  Peers      : {} online, {} total",
        online.len(),
        peers.len()
    );
    for p in peers {
        let state = if p.online {
            format!("online via {} ({})", p.via.label(), p.addr)
        } else {
            format!("offline (last {})", p.addr)
        };
        let trust = if p.fleet_verified { "fleet" } else { "other" };
        println!("    - {} [{}] · {} · {}", p.name, p.platform, trust, state);
    }

    if cfg!(target_os = "linux") {
        println!(
            "  Tip        : If ufw/firewalld is enabled, allow TCP port {} and UDP 5353 (mDNS).",
            cfg.port
        );
    }
    Ok(())
}
