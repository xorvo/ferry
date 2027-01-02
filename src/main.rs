use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Parser, Subcommand};
use ferry::{
    client::{self, ClientConn, prepare_paths},
    crypto::{FleetKey, Identity, normalize_pin},
    desktop,
    discovery::{DiscoveredPeer, ReachVia, discover_peers, probe_one},
    doctor, expiry,
    model::{
        Config, DEFAULT_PORT, Destination, INBOX, Lifetime, MAX_FOLDERS, MAX_TEXT_BYTES, Policy,
    },
    picker,
    protocol::{ControlRequest, ControlResponse, OfferDecision},
    server::{self, DaemonOptions},
};
use std::{
    io::{self, IsTerminal, Read, Write},
    net::{SocketAddr, ToSocketAddrs},
    path::PathBuf,
    process::ExitCode,
    time::Duration,
};

#[derive(Parser)]
#[command(
    version,
    about,
    after_help = "First time? Run 'ferry init' on one device and 'ferry join' on your others."
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Args, Clone)]
struct Choice {
    /// A folder name approved by the receiver.
    #[arg(long, conflicts_with = "temp")]
    folder: Option<String>,
    /// Request a temporary copy on a receiver with expiry enabled.
    #[arg(long)]
    temp: Option<Lifetime>,
}

impl Choice {
    fn resolve(self) -> Option<Destination> {
        self.folder
            .map(Destination::Folder)
            .or_else(|| self.temp.map(Destination::Temporary))
    }
}

#[derive(Subcommand)]
enum Command {
    /// Create a new personal Ferry fleet and show its QR code & join token.
    Init {
        /// Optional display name for this device.
        #[arg(long)]
        name: Option<String>,
        /// Optional TCP port for the Ferry daemon (default 7337).
        #[arg(long)]
        port: Option<u16>,
        /// Replace an existing Fleet Key (rotates fleet membership).
        #[arg(long)]
        rotate: bool,
    },
    /// Show your fleet QR/token and open a temporary 6-digit LAN PIN window.
    Invite {
        /// How long the 6-digit LAN PIN stays open, in minutes (1–30).
        #[arg(long, default_value_t = 5)]
        minutes: u64,
        /// Show QR/token only without waiting for a LAN PIN join.
        #[arg(long)]
        token_only: bool,
    },
    /// Join an existing Ferry fleet via token or 6-digit LAN PIN.
    Join {
        /// Optional ferry://join?v=2&k=... token. Omit to join over LAN with a 6-digit PIN.
        token: Option<String>,
        /// 6-digit PIN displayed by 'ferry invite' on another device.
        #[arg(long)]
        pin: Option<String>,
        /// Optional host[:port] of the inviting device (skips LAN discovery).
        #[arg(long)]
        from: Option<String>,
    },
    /// Discover and list online Ferry devices on LAN and Tailscale.
    Devices {
        /// Include non-fleet devices visible on LAN/Tailscale.
        #[arg(long)]
        all: bool,
    },
    /// Send files, a folder, text (--text), or stdin (-). Omit --to to open the picker.
    Send {
        /// File path(s), a single directory, or '-' for stdin text.
        paths: Vec<PathBuf>,
        /// Target device name, device ID prefix, or host[:port].
        #[arg(long)]
        to: Option<String>,
        /// Send a text snippet or URL instead of files.
        #[arg(long)]
        text: Option<String>,
        /// Also save received text as a file in Inbox/Temporary (in addition to clipboard).
        #[arg(long)]
        save: bool,
        #[command(flatten)]
        choice: Choice,
        /// Validate input and target without sending data.
        #[arg(long)]
        dry_run: bool,
    },
    /// Send the current system clipboard to another device.
    Clip {
        /// Target device name, device ID prefix, or host[:port].
        #[arg(long)]
        to: Option<String>,
        /// Also save received text as a file in Inbox/Temporary.
        #[arg(long)]
        save: bool,
        #[command(flatten)]
        choice: Choice,
        #[arg(long)]
        dry_run: bool,
    },
    /// Allow an existing local directory to receive files by name.
    Allow { name: String, directory: PathBuf },
    /// Stop accepting a named destination on this receiver.
    Disallow { name: String },
    /// Manage your Fleet (name, visibility, approver permission, join approvals).
    Fleet {
        #[command(subcommand)]
        action: FleetAction,
    },
    /// View or set receive policy (ask, fleet-only, open).
    Policy { mode: Option<Policy> },
    /// List incoming transfers waiting for approval (ask mode).
    Pending,
    /// Accept a pending incoming transfer by ID (optionally trusting the sender).
    Accept {
        /// Transfer ID (or prefix) from 'ferry pending'.
        id: String,
        /// Also add this sender to your trusted devices (auto-accept future sends).
        #[arg(long)]
        trust: bool,
    },
    /// Decline a pending incoming transfer by ID.
    Decline {
        /// Transfer ID (or prefix) from 'ferry pending'.
        id: String,
    },
    /// Set your default destination when sending to a specific device.
    SetDefault {
        device: String,
        #[command(flatten)]
        choice: Choice,
    },
    /// Rename this device's advertised display name.
    Rename { name: String },
    /// Block a device ID from sending to this computer.
    Block { device_id: String },
    /// Unblock a previously blocked device ID.
    Unblock { device_id: String },
    /// Show this computer's identity, daemon status, folders, and policy.
    Status,
    /// Run network, mDNS, Tailscale, and daemon diagnostics.
    Doctor,
    /// Process expired temporary files once.
    Clean,
    /// Run the Ferry daemon (TLS receiver, mDNS advertiser, expiry sweeper) in the foreground.
    Daemon {
        /// Override listening port (default from config, 7337).
        #[arg(long)]
        port: Option<u16>,
        /// Bind address (default 0.0.0.0).
        #[arg(long, default_value = "0.0.0.0")]
        bind: String,
        /// Disable mDNS advertising (useful for isolated tests).
        #[arg(long)]
        no_mdns: bool,
    },
}

#[derive(Subcommand)]
enum FleetAction {
    /// Show current Fleet name, visibility, and approver permission.
    Status,
    /// Initialize a new Fleet on this device with a name.
    Create {
        /// Human-friendly Fleet name (e.g. "Horvo's Fleet").
        name: String,
        /// Create as a hidden fleet (join via QR/PIN only).
        #[arg(long)]
        hidden: bool,
    },
    /// Rename your Fleet on this device.
    Rename { name: String },
    /// Set whether this Fleet is visible to new devices on LAN/Tailscale.
    Visibility {
        /// "visible" or "hidden"
        mode: String,
    },
    /// Set whether this device is allowed to approve Fleet join requests.
    Approver {
        /// "on" or "off"
        mode: String,
    },
    /// Configure whether this device acts as a Fleet Hub (buffers transfers for offline Fleet peers).
    Hub {
        /// "on", "off", or "status"
        mode: String,
    },
    /// Pull any pending buffered transfers addressed to this device from online Fleet Hubs.
    Pull {
        /// Optional specific Hub address (host[:port]) instead of auto-discovering Hubs.
        #[arg(long)]
        from: Option<String>,
    },
    /// Approve a pending Fleet join request by request ID (or prefix).
    Approve { id: String },
    /// Decline a pending Fleet join request by request ID (or prefix).
    Decline { id: String },
}

fn pick_best_hub<'a>(
    peers: &'a [DiscoveredPeer],
    exclude_device_id: &str,
) -> Option<&'a DiscoveredPeer> {
    peers
        .iter()
        .filter(|p| {
            p.online && p.fleet_verified && p.can_buffer && p.device_id != exclude_device_id
        })
        .min_by_key(|p| {
            let is_desktop = matches!(p.platform.as_str(), "macos" | "linux");
            (!is_desktop, p.via, p.name.to_lowercase())
        })
}

fn is_hub_failover_error(err: &anyhow::Error) -> bool {
    let msg = format!("{err:#}").to_lowercase();
    !(msg.contains("declined")
        || msg.contains("rejected")
        || msg.contains("fleet only")
        || msg.contains("blocked")
        || msg.contains("cancelled")
        || msg.contains("403"))
}

async fn resolve_target(
    to: &str,
    identity: &Identity,
    cfg: &Config,
    peers: &[DiscoveredPeer],
) -> Result<DiscoveredPeer> {
    let lower = to.to_lowercase();
    let online_matches: Vec<&DiscoveredPeer> = peers
        .iter()
        .filter(|p| {
            p.online
                && (p.name.to_lowercase() == lower
                    || p.device_id.starts_with(&lower)
                    || p.addr.ip().to_string() == to)
        })
        .collect();
    if online_matches.len() == 1 {
        return Ok(online_matches[0].clone());
    }
    if online_matches.len() > 1 {
        bail!(
            "Multiple online devices match '{to}'. Use a device ID prefix or explicit host:port."
        );
    }

    // Match offline Fleet peers when an online Fleet Hub can buffer for them!
    let offline_matches: Vec<&DiscoveredPeer> = peers
        .iter()
        .filter(|p| {
            !p.online
                && p.fleet_verified
                && (p.name.to_lowercase() == lower
                    || p.device_id.starts_with(&lower)
                    || p.addr.ip().to_string() == to)
        })
        .collect();
    if offline_matches.len() == 1 {
        return Ok(offline_matches[0].clone());
    }

    // Fallback: direct host[:port] resolution
    let host_port = if to.contains(':') {
        to.to_owned()
    } else {
        format!("{to}:{DEFAULT_PORT}")
    };
    let addr: SocketAddr = host_port
        .to_socket_addrs()
        .with_context(|| {
            format!("Unknown device '{to}'. Run 'ferry devices' to see online peers.")
        })?
        .find(|a| a.is_ipv4())
        .or_else(|| host_port.to_socket_addrs().ok()?.next())
        .with_context(|| format!("Could not resolve '{to}'"))?;
    let fk = cfg
        .fleet_key
        .as_deref()
        .and_then(|h| FleetKey::from_hex(h).ok());
    let (info, verified) = probe_one(addr, &identity.device_id, fk)
        .await
        .with_context(|| format!("Could not reach Ferry daemon at {addr}"))?;
    let default_dest = cfg.default_for(&info.device_id, &info.name);
    Ok(DiscoveredPeer {
        device_id: info.device_id,
        name: info.name,
        platform: info.platform,
        addr,
        via: if ferry::discovery::is_tailscale_ip(addr.ip()) {
            ReachVia::Tailscale
        } else {
            ReachVia::Lan
        },
        fleet_verified: verified,
        fleet_id: info.fleet_id,
        fleet_name: info.fleet_name,
        fleet_visible: info.fleet_visible,
        can_approve_joins: info.can_approve_joins,
        can_buffer: info.can_buffer,
        ips: info.ips,
        policy: info.policy,
        inviting: info.inviting,
        online: true,
        folders: info.folders,
        temporary: info.temporary,
        default_dest,
    })
}

async fn notify_daemon_reload() {
    let _ = server::send_control(ControlRequest::Reload).await;
}

async fn resolve_pending_id(prefix: &str) -> Result<String> {
    if let Ok(ControlResponse::State(snap)) =
        server::send_control(ControlRequest::GetState { gui_client: false }).await
    {
        let matches: Vec<_> = snap
            .pending_offers
            .iter()
            .filter(|p| p.transfer_id == prefix || p.transfer_id.starts_with(prefix))
            .collect();
        if matches.len() == 1 {
            return Ok(matches[0].transfer_id.clone());
        }
        if matches.len() > 1 {
            bail!("Multiple pending transfers match '{prefix}'. Use a longer ID prefix.");
        }
    }
    Ok(prefix.to_owned())
}

async fn maybe_save_trusted_fleet(token: Option<&str>, peer_name: &str) {
    let Some(tok) = token else { return };
    let Ok(fk) = FleetKey::from_token(tok) else {
        return;
    };
    if Config::edit(|c| {
        c.fleet_key = Some(fk.to_hex());
        Ok(())
    })
    .is_ok()
    {
        notify_daemon_reload().await;
        println!("Trusted by {peer_name} — future transfers will auto-accept.");
    }
}

async fn run_send_text(
    text: String,
    to: Option<String>,
    save: bool,
    choice: Choice,
    dry_run: bool,
) -> Result<()> {
    ensure!(!text.is_empty(), "Nothing to send (empty text)");
    ensure!(text.len() <= MAX_TEXT_BYTES, "Text exceeds the 1 MiB limit");
    let identity = Identity::load_or_create()?;
    let cfg = Config::read()?;
    let peers = discover_peers(&identity, &cfg, Duration::from_millis(650), true).await?;
    let choice = choice.resolve();

    let (peer, dest) = select_peer_and_dest(
        to,
        choice,
        &identity,
        &cfg,
        &peers,
        &format!("Text ({} bytes)", text.len()),
        dry_run,
    )
    .await?;
    let Some(peer) = peer else {
        return Ok(());
    };

    let hub = if peer.fleet_verified {
        pick_best_hub(&peers, &peer.device_id)
    } else {
        None
    };

    if dry_run {
        if !peer.online
            && let Some(h) = hub
        {
            println!(
                "Dry run · text ({} bytes) → {} (offline · via hub {}) · {}",
                text.len(),
                peer.name,
                h.name,
                dest.label()
            );
        } else {
            println!(
                "Dry run · text ({} bytes) → {} ({}) · {}",
                text.len(),
                peer.name,
                peer.via.label(),
                dest.label()
            );
        }
        return Ok(());
    }

    let fk = cfg
        .fleet_key
        .as_deref()
        .and_then(|h| FleetKey::from_hex(h).ok());

    if !peer.online {
        let h = hub.with_context(|| {
            format!(
                "{} is offline and no online Fleet Hub is available to buffer this transfer",
                peer.name
            )
        })?;
        eprintln!(
            "{} is offline — buffering via hub {} ({})…",
            peer.name,
            h.name,
            h.via.label()
        );
        let mut hub_conn = ClientConn::connect(
            h.addr,
            identity.device_id.clone(),
            fk,
            Duration::from_secs(5),
        )
        .await?;
        let _ = hub_conn
            .send_text_via_hub(&peer.device_id, &peer.name, &cfg.name, text, dest, save)
            .await?;
        println!(
            "Queued text on hub {} for {} · delivers automatically when online",
            h.name, peer.name
        );
        return Ok(());
    }

    let direct_res: Result<ferry::client::TextSendResult> = async {
        let mut conn = ClientConn::connect(
            peer.addr,
            identity.device_id.clone(),
            fk.clone(),
            Duration::from_secs(5),
        )
        .await?;
        conn.send_text(&cfg.name, text.clone(), dest.clone(), save)
            .await
    }
    .await;

    match direct_res {
        Ok(res) => {
            match (res.clipboard, res.saved_as) {
                (true, Some(file)) => println!(
                    "Sent text → {} · copied to clipboard & saved as {file}",
                    peer.name
                ),
                (true, None) => println!("Sent text → {} · copied to clipboard", peer.name),
                (false, Some(file)) => println!("Sent text → {} · saved as {file}", peer.name),
                (false, None) => println!("Sent text → {}", peer.name),
            }
            maybe_save_trusted_fleet(res.received_fleet_token.as_deref(), &peer.name).await;
            Ok(())
        }
        Err(err) => {
            if is_hub_failover_error(&err)
                && let Some(h) = hub
            {
                eprintln!(
                    "Direct connection to {} failed ({err:#}) — switching to hub {}…",
                    peer.name, h.name
                );
                let mut hub_conn = ClientConn::connect(
                    h.addr,
                    identity.device_id.clone(),
                    fk,
                    Duration::from_secs(5),
                )
                .await?;
                let _ = hub_conn
                    .send_text_via_hub(&peer.device_id, &peer.name, &cfg.name, text, dest, save)
                    .await?;
                println!(
                    "Queued text on hub {} for {} · delivers automatically when online",
                    h.name, peer.name
                );
                return Ok(());
            }
            Err(err)
        }
    }
}

async fn select_peer_and_dest(
    to: Option<String>,
    choice: Option<Destination>,
    identity: &Identity,
    cfg: &Config,
    peers: &[DiscoveredPeer],
    label: &str,
    dry_run: bool,
) -> Result<(Option<DiscoveredPeer>, Destination)> {
    if let Some(target) = to {
        let peer = resolve_target(&target, identity, cfg, peers).await?;
        let dest = choice.unwrap_or_else(|| peer.default_dest.clone());
        return Ok((Some(peer), dest));
    }
    ensure!(
        choice.is_none(),
        "Use --to with --folder or --temp, or pick options with → in the picker"
    );
    ensure!(
        io::stdin().is_terminal() && io::stdout().is_terminal(),
        "Use --to outside an interactive terminal"
    );
    let selectable: Vec<DiscoveredPeer> = peers
        .iter()
        .filter(|p| p.online && (p.fleet_verified || cfg.fleet_key.is_none()))
        .cloned()
        .collect();
    let pool = if selectable.is_empty() {
        peers.iter().filter(|p| p.online).cloned().collect()
    } else {
        selectable
    };
    ensure!(
        !pool.is_empty(),
        "No online Ferry devices discovered. Run 'ferry doctor' to check connectivity."
    );
    let Some((idx, dest)) = picker::run(&pool, label, dry_run)? else {
        return Ok((None, Destination::default()));
    };
    Ok((Some(pool[idx].clone()), dest))
}

async fn run(command: Option<Command>) -> Result<()> {
    match command.unwrap_or(Command::Devices { all: false }) {
        Command::Init { name, port, rotate } => {
            let identity = Identity::load_or_create()?;
            let current = Config::read()?;
            if current.fleet_key.is_some() && !rotate {
                let fk = FleetKey::from_hex(current.fleet_key.as_deref().unwrap())?;
                println!(
                    "Already in fleet {}. Pass --rotate to generate a new Fleet Key.",
                    &fk.fleet_id()[..12]
                );
                println!("\n{}\n", fk.render_qr()?);
                println!("Join token:\n  {}", fk.to_token());
                return Ok(());
            }
            let fk = FleetKey::generate();
            let cfg = Config::edit(|c| {
                if let Some(n) = name {
                    c.name = n;
                }
                if let Some(p) = port {
                    c.port = p;
                }
                c.fleet_key = Some(fk.to_hex());
                Ok(())
            })?;
            notify_daemon_reload().await;
            println!(
                "Initialized Ferry fleet {} on {} (device {})",
                &fk.fleet_id()[..12],
                cfg.name,
                &identity.device_id[..12]
            );
            println!("\n{}\n", fk.render_qr()?);
            println!("On another device, run:");
            println!("  ferry join '{}'", fk.to_token());
            println!(
                "Or run 'ferry invite' here to join another device on LAN with a 6-digit PIN."
            );
        }
        Command::Invite {
            minutes,
            token_only,
        } => {
            let cfg = Config::read()?;
            let fk_hex = cfg
                .fleet_key
                .as_deref()
                .context("Not in a fleet yet. Run 'ferry init' first.")?;
            let fk = FleetKey::from_hex(fk_hex)?;
            println!("{}\n", fk.render_qr()?);
            println!("Join token:\n  {}\n", fk.to_token());
            if token_only {
                return Ok(());
            }
            let ttl_secs = minutes.clamp(1, 30) * 60;
            match server::send_control(ControlRequest::OpenInvite { ttl_secs }).await {
                Ok(ControlResponse::InviteOpened { pin, port, .. }) => {
                    println!(
                        "LAN PIN open for {minutes} min on port {port}:  {}-{}",
                        &pin[..3],
                        &pin[3..]
                    );
                    println!("On the new device, run:  ferry join");
                    println!("Press Ctrl-C to close early.");
                    tokio::select! {
                        _ = tokio::signal::ctrl_c() => {
                            let _ = server::send_control(ControlRequest::CloseInvite).await;
                            println!("\nInvite closed.");
                        }
                        _ = tokio::time::sleep(Duration::from_secs(ttl_secs)) => {
                            let _ = server::send_control(ControlRequest::CloseInvite).await;
                            println!("\nInvite expired.");
                        }
                    }
                }
                Ok(ControlResponse::Error { message }) => bail!("{message}"),
                _ => {
                    println!(
                        "Note: Ferry daemon is not running locally, so LAN PIN join is unavailable."
                    );
                    println!(
                        "Start the daemon ('ferry daemon') or paste the join token above on the new device."
                    );
                }
            }
        }
        Command::Join { token, pin, from } => {
            let identity = Identity::load_or_create()?;
            let cfg = Config::read()?;
            let fk = if let Some(tok) = token {
                FleetKey::from_token(&tok)?
            } else {
                let target_addr: SocketAddr = if let Some(host) = from {
                    let hp = if host.contains(':') {
                        host
                    } else {
                        format!("{host}:{DEFAULT_PORT}")
                    };
                    hp.to_socket_addrs()?
                        .find(|a| a.is_ipv4())
                        .or_else(|| hp.to_socket_addrs().ok()?.next())
                        .context("Could not resolve --from host")?
                } else {
                    eprintln!("Searching LAN & Tailscale for an inviting Ferry device...");
                    let peers =
                        discover_peers(&identity, &cfg, Duration::from_millis(1000), false).await?;
                    let inviting: Vec<_> = peers.into_iter().filter(|p| p.inviting).collect();
                    ensure!(
                        !inviting.is_empty(),
                        "No inviting device found. Run 'ferry invite' on an existing fleet device, or pass a join token."
                    );
                    let chosen = &inviting[0];
                    println!(
                        "Found inviting device: {} ({} · {})",
                        chosen.name,
                        chosen.via.label(),
                        chosen.addr
                    );
                    chosen.addr
                };
                let pin_str = if let Some(p) = pin {
                    normalize_pin(&p)?
                } else {
                    eprint!("Enter 6-digit PIN: ");
                    io::stderr().flush()?;
                    let mut line = String::new();
                    io::stdin().read_line(&mut line)?;
                    normalize_pin(&line)?
                };
                let mut conn = ClientConn::connect(
                    target_addr,
                    identity.device_id.clone(),
                    None,
                    Duration::from_secs(5),
                )
                .await?;
                conn.join_via_pin(&identity, &cfg.name, &pin_str).await?
            };
            Config::edit(|c| {
                c.fleet_key = Some(fk.to_hex());
                Ok(())
            })?;
            notify_daemon_reload().await;
            println!(
                "Joined Ferry fleet {} on {}",
                &fk.fleet_id()[..12],
                cfg.name
            );
        }
        Command::Devices { all } => {
            let identity = Identity::load_or_create()?;
            let cfg = Config::read()?;
            let peers = discover_peers(&identity, &cfg, Duration::from_millis(750), true).await?;
            let shown: Vec<_> = peers
                .into_iter()
                .filter(|p| all || p.fleet_verified || cfg.fleet_key.is_none())
                .collect();
            if shown.is_empty() {
                if cfg.fleet_key.is_none() {
                    println!(
                        "No devices found. Run 'ferry init' or 'ferry join' to set up your fleet."
                    );
                } else {
                    println!(
                        "No fleet devices discovered. Run 'ferry doctor' to check connectivity."
                    );
                }
                return Ok(());
            }
            let any_hub = shown
                .iter()
                .find(|p| p.online && p.fleet_verified && p.can_buffer)
                .map(|p| p.name.clone());
            for p in shown {
                let badge = if !p.online {
                    if p.fleet_verified
                        && let Some(ref hub_name) = any_hub
                    {
                        format!("offline · via hub {hub_name}")
                    } else {
                        "offline".to_owned()
                    }
                } else {
                    let hub_tag = if p.can_buffer { " · hub" } else { "" };
                    format!("online · {} ({}){hub_tag}", p.via.label(), p.addr.ip())
                };
                let (trust, access) = if p.fleet_verified {
                    ("●", "auto-accept")
                } else {
                    match p.policy {
                        Policy::Ask => ("○", "asks to accept"),
                        Policy::Open => ("○", "open"),
                        Policy::FleetOnly => ("⊘", "fleet only"),
                    }
                };
                println!(
                    "{trust} {} [{}] · {access} · default {} · {}{} · {}",
                    p.name,
                    p.platform,
                    p.default_dest.label(),
                    p.folders.join(", "),
                    if p.temporary { " + temporary" } else { "" },
                    badge
                );
            }
        }
        Command::Send {
            paths,
            to,
            text,
            save,
            choice,
            dry_run,
        } => {
            if let Some(txt) = text {
                ensure!(paths.is_empty(), "Pass either paths or --text, not both");
                return run_send_text(txt, to, save, choice, dry_run).await;
            }
            if paths.len() == 1 && paths[0].as_os_str() == "-" {
                let mut buf = String::new();
                io::stdin().read_to_string(&mut buf)?;
                return run_send_text(buf, to, save, choice, dry_run).await;
            }
            ensure!(
                !paths.is_empty(),
                "Provide file(s), a folder, '--text ...', or '-' for stdin"
            );
            let payload = prepare_paths(&paths)?;
            let identity = Identity::load_or_create()?;
            let cfg = Config::read()?;
            let peers = discover_peers(&identity, &cfg, Duration::from_millis(650), true).await?;
            let (peer, dest) = select_peer_and_dest(
                to,
                choice.resolve(),
                &identity,
                &cfg,
                &peers,
                &payload.summary_label,
                dry_run,
            )
            .await?;
            let Some(peer) = peer else {
                return Ok(());
            };
            ensure!(
                peer.options().contains(&dest),
                "Destination '{}' is not enabled on {}",
                dest.label(),
                peer.name
            );
            let hub = if peer.fleet_verified {
                pick_best_hub(&peers, &peer.device_id)
            } else {
                None
            };
            if dry_run {
                if !peer.online
                    && let Some(h) = hub
                {
                    println!(
                        "Dry run · {} → {} (offline · via hub {}) · {}",
                        payload.summary_label,
                        peer.name,
                        h.name,
                        dest.label()
                    );
                } else {
                    println!(
                        "Dry run · {} → {} ({}) · {}",
                        payload.summary_label,
                        peer.name,
                        peer.via.label(),
                        dest.label()
                    );
                }
                return Ok(());
            }
            let fk = cfg
                .fleet_key
                .as_deref()
                .and_then(|h| FleetKey::from_hex(h).ok());
            let total_bytes = payload.total_bytes;

            if !peer.online {
                let h = hub.with_context(|| {
                    format!(
                        "{} is offline and no online Fleet Hub is available to buffer this transfer",
                        peer.name
                    )
                })?;
                eprintln!(
                    "{} is offline — buffering {} via hub {} ({}) · {}",
                    peer.name,
                    payload.summary_label,
                    h.name,
                    h.via.label(),
                    dest.label()
                );
                let mut hub_conn = ClientConn::connect(
                    h.addr,
                    identity.device_id.clone(),
                    fk,
                    Duration::from_secs(7),
                )
                .await?;
                let res = hub_conn
                    .send_payload_via_hub(
                        &peer.device_id,
                        &peer.name,
                        &cfg.name,
                        payload,
                        dest.clone(),
                        true,
                    )
                    .await?;
                println!(
                    "Queued {} ({}) on hub {} for {} · delivers automatically when online",
                    if res.saved.len() == 1 {
                        res.saved[0].saved_as.clone()
                    } else {
                        format!("{} files", res.saved.len())
                    },
                    client::human_bytes(total_bytes),
                    h.name,
                    peer.name
                );
                return Ok(());
            }

            eprintln!(
                "Sending {} → {} ({}) · {}",
                payload.summary_label,
                peer.name,
                peer.via.label(),
                dest.label()
            );
            let direct_res: Result<ferry::client::PayloadSendResult> = async {
                let mut conn = ClientConn::connect(
                    peer.addr,
                    identity.device_id.clone(),
                    fk.clone(),
                    Duration::from_secs(7),
                )
                .await?;
                conn.send_payload(&cfg.name, payload, dest.clone(), true)
                    .await
            }
            .await;

            match direct_res {
                Ok(res) => {
                    let saved = res.saved;
                    if saved.len() == 1 {
                        let item = &saved[0];
                        println!(
                            "Sent {} → {} · {} · {} · SHA-256 verified",
                            item.saved_as,
                            peer.name,
                            dest.label(),
                            client::human_bytes(item.size)
                        );
                    } else {
                        println!(
                            "Sent {} files ({}) → {} · {} · SHA-256 verified",
                            saved.len(),
                            client::human_bytes(total_bytes),
                            peer.name,
                            dest.label()
                        );
                    }
                    maybe_save_trusted_fleet(res.received_fleet_token.as_deref(), &peer.name).await;
                }
                Err(err) => {
                    if is_hub_failover_error(&err)
                        && let Some(h) = hub
                    {
                        eprintln!(
                            "Direct connection to {} interrupted ({err:#}) — switching to hub {}…",
                            peer.name, h.name
                        );
                        let fresh_payload = prepare_paths(&paths)?;
                        let mut hub_conn = ClientConn::connect(
                            h.addr,
                            identity.device_id.clone(),
                            fk,
                            Duration::from_secs(7),
                        )
                        .await?;
                        let res = hub_conn
                            .send_payload_via_hub(
                                &peer.device_id,
                                &peer.name,
                                &cfg.name,
                                fresh_payload,
                                dest.clone(),
                                true,
                            )
                            .await?;
                        println!(
                            "Queued {} ({}) on hub {} for {} · delivers automatically when online",
                            if res.saved.len() == 1 {
                                res.saved[0].saved_as.clone()
                            } else {
                                format!("{} files", res.saved.len())
                            },
                            client::human_bytes(total_bytes),
                            h.name,
                            peer.name
                        );
                    } else {
                        return Err(err);
                    }
                }
            }
        }
        Command::Clip {
            to,
            save,
            choice,
            dry_run,
        } => {
            let text = desktop::read_clipboard()?;
            run_send_text(text, to, save, choice, dry_run).await?;
        }
        Command::Allow { name, directory } => {
            ferry::model::alias(&name)?;
            ensure!(name != INBOX, "Inbox is reserved");
            let dir = directory.canonicalize()?;
            ensure!(
                dir.is_dir() && dir.to_str().is_some(),
                "Expected an existing UTF-8 directory"
            );
            Config::edit(|cfg| {
                ensure!(cfg.folders.len() + 1 < MAX_FOLDERS, "Too many folders");
                ensure!(
                    !cfg.folders.contains_key(&name),
                    "Name already exists. Disallow it first."
                );
                cfg.folders.insert(name.clone(), dir.clone());
                Ok(())
            })?;
            println!("Allowed {name} → {}", dir.display());
        }
        Command::Disallow { name } => {
            Config::edit(|cfg| {
                cfg.folders
                    .remove(&name)
                    .context("Unknown folder or built-in Inbox")?;
                Ok(())
            })?;
            println!("Removed folder {name}. Existing files are unchanged.");
        }
        Command::Fleet { action } => match action {
            FleetAction::Status => {
                let cfg = Config::read()?;
                if let Some(fk) = cfg
                    .fleet_key
                    .as_deref()
                    .and_then(|h| FleetKey::from_hex(h).ok())
                {
                    println!(
                        "Fleet · {} ({})",
                        cfg.effective_fleet_name(),
                        &fk.fleet_id()[..12]
                    );
                    println!(
                        "Visibility · {}",
                        if cfg.fleet_visible {
                            "visible (new devices can request to join)"
                        } else {
                            "hidden (QR/PIN only)"
                        }
                    );
                    println!(
                        "Can approve joins · {}",
                        if cfg.can_approve_joins { "yes" } else { "no" }
                    );
                    let now = expiry::now().unwrap_or(0);
                    let (q_count, q_bytes, _) = ferry::hub::queue_snapshot(now);
                    println!(
                        "Fleet Hub buffer · {} (cap {}, TTL {}d, currently {} queued / {})",
                        if cfg.fleet_hub { "enabled" } else { "disabled" },
                        client::human_bytes(cfg.hub_max_bytes),
                        cfg.hub_ttl_secs / 86_400,
                        q_count,
                        client::human_bytes(q_bytes),
                    );
                } else {
                    println!(
                        "Not in a Fleet yet. Run 'ferry fleet create \"My Fleet\"' or 'ferry join'."
                    );
                }
            }
            FleetAction::Create { name, hidden } => {
                ferry::model::display_name(&name)?;
                let fk = FleetKey::generate();
                Config::edit(|cfg| {
                    if cfg.fleet_key.is_none() {
                        cfg.fleet_key = Some(fk.to_hex());
                    }
                    cfg.fleet_name = Some(name.trim().to_owned());
                    cfg.fleet_visible = !hidden;
                    Ok(())
                })?;
                notify_daemon_reload().await;
                println!(
                    "Fleet \"{}\" ready ({})",
                    name.trim(),
                    if hidden { "hidden" } else { "visible" }
                );
            }
            FleetAction::Rename { name } => {
                ferry::model::display_name(&name)?;
                Config::edit(|cfg| {
                    cfg.fleet_name = Some(name.trim().to_owned());
                    Ok(())
                })?;
                notify_daemon_reload().await;
                println!("Fleet renamed to \"{}\"", name.trim());
            }
            FleetAction::Visibility { mode } => {
                let visible = match mode.to_lowercase().as_str() {
                    "visible" | "on" | "true" => true,
                    "hidden" | "off" | "false" => false,
                    _ => bail!("Expected 'visible' or 'hidden'"),
                };
                Config::edit(|cfg| {
                    cfg.fleet_visible = visible;
                    Ok(())
                })?;
                notify_daemon_reload().await;
                println!(
                    "Fleet visibility set to {}",
                    if visible { "visible" } else { "hidden" }
                );
            }
            FleetAction::Approver { mode } => {
                let can = match mode.to_lowercase().as_str() {
                    "on" | "yes" | "true" => true,
                    "off" | "no" | "false" => false,
                    _ => bail!("Expected 'on' or 'off'"),
                };
                Config::edit(|cfg| {
                    cfg.can_approve_joins = can;
                    Ok(())
                })?;
                notify_daemon_reload().await;
                println!(
                    "Fleet join approval on this device: {}",
                    if can { "enabled" } else { "disabled" }
                );
            }
            FleetAction::Hub { mode } => match mode.to_lowercase().as_str() {
                "status" => {
                    let cfg = Config::read()?;
                    let now = expiry::now().unwrap_or(0);
                    let (cnt, bytes, items) = ferry::hub::queue_snapshot(now);
                    println!(
                        "Fleet Hub · {} · cap {} · TTL {}d · {} queued ({})",
                        if cfg.fleet_hub { "enabled" } else { "disabled" },
                        client::human_bytes(cfg.hub_max_bytes),
                        cfg.hub_ttl_secs / 86_400,
                        cnt,
                        client::human_bytes(bytes),
                    );
                    for item in items {
                        println!(
                            "  {} · {} → {} · {}",
                            &item.bundle_id[..8],
                            item.sender_name,
                            item.target_name,
                            item.summary
                        );
                    }
                }
                "on" | "yes" | "true" => {
                    Config::edit(|cfg| {
                        cfg.fleet_hub = true;
                        Ok(())
                    })?;
                    notify_daemon_reload().await;
                    println!("Fleet Hub buffer enabled on this device.");
                }
                "off" | "no" | "false" => {
                    Config::edit(|cfg| {
                        cfg.fleet_hub = false;
                        Ok(())
                    })?;
                    notify_daemon_reload().await;
                    println!("Fleet Hub buffer disabled on this device.");
                }
                _ => bail!("Expected 'on', 'off', or 'status'"),
            },
            FleetAction::Pull { from } => {
                let identity = Identity::load_or_create()?;
                let cfg = Config::read()?;
                let mut total = 0usize;
                if let Some(raw) = from {
                    let host_port = if raw.contains(':') {
                        raw
                    } else {
                        format!("{raw}:{DEFAULT_PORT}")
                    };
                    let addr: SocketAddr = host_port
                        .to_socket_addrs()?
                        .find(|a| a.is_ipv4())
                        .or_else(|| host_port.to_socket_addrs().ok()?.next())
                        .context("Could not resolve hub address")?;
                    total += server::pull_pending_from_hub(addr, &identity, &cfg).await?;
                } else {
                    let peers =
                        discover_peers(&identity, &cfg, Duration::from_millis(650), false).await?;
                    for p in peers
                        .iter()
                        .filter(|p| p.online && p.fleet_verified && p.can_buffer)
                    {
                        if let Ok(n) =
                            server::pull_pending_from_hub(p.addr, &identity, &cfg).await
                        {
                            total += n;
                        }
                    }
                }
                if total == 0 {
                    println!("No pending buffered transfers in Fleet Hubs.");
                } else {
                    println!("Delivered {total} buffered transfer(s) from Fleet Hub.");
                }
            }
            FleetAction::Approve { ref id } | FleetAction::Decline { ref id } => {
                let approve = matches!(action, FleetAction::Approve { .. });
                let full_id =
                    match server::send_control(ControlRequest::GetState { gui_client: false })
                        .await?
                    {
                        ControlResponse::State(snap) => {
                            let matches: Vec<_> = snap
                                .pending_join_requests
                                .iter()
                                .filter(|r| r.request_id.starts_with(id.as_str()))
                                .collect();
                            if matches.len() == 1 {
                                matches[0].request_id.clone()
                            } else if matches.is_empty() {
                                id.clone()
                            } else {
                                bail!("Multiple pending join requests match '{id}'");
                            }
                        }
                        _ => id.clone(),
                    };
                match server::send_control(ControlRequest::RespondJoinRequest {
                    request_id: full_id,
                    approve,
                })
                .await?
                {
                    ControlResponse::Ok { .. } => {
                        println!(
                            "{}",
                            if approve {
                                "Approved device into your Fleet."
                            } else {
                                "Declined Fleet join request."
                            }
                        );
                    }
                    ControlResponse::Error { message } => bail!("{message}"),
                    _ => bail!("Unexpected daemon response"),
                }
            }
        },
        Command::Policy { mode } => {
            if let Some(p) = mode {
                Config::edit(|cfg| {
                    cfg.policy = p;
                    Ok(())
                })?;
                notify_daemon_reload().await;
                println!("Receive policy set to {}", p.label());
            } else {
                let cfg = Config::read()?;
                println!("Receive policy: {}", cfg.policy.label());
            }
        }
        Command::Pending => {
            match server::send_control(ControlRequest::GetState { gui_client: false }).await? {
                ControlResponse::State(snap) => {
                    if snap.pending_offers.is_empty() && snap.pending_join_requests.is_empty() {
                        println!("No pending transfers or Fleet join requests.");
                    } else {
                        for p in snap.pending_offers {
                            println!(
                                "{}  from {}  {}  → {}",
                                &p.transfer_id[..12.min(p.transfer_id.len())],
                                p.sender_name,
                                p.summary,
                                p.destination
                            );
                        }
                        for j in snap.pending_join_requests {
                            println!(
                                "join:{}  {} ({})  code {}  → ferry fleet approve {}",
                                &j.request_id[..12.min(j.request_id.len())],
                                j.name,
                                j.platform,
                                j.safety_code,
                                &j.request_id[..12.min(j.request_id.len())]
                            );
                        }
                    }
                }
                ControlResponse::Error { message } => bail!("{message}"),
                _ => bail!("Unexpected daemon response"),
            }
        }
        Command::Accept { id, trust } => {
            let full_id = resolve_pending_id(&id).await?;
            let decision = if trust {
                OfferDecision::AcceptAndTrust
            } else {
                OfferDecision::Accept
            };
            match server::send_control(ControlRequest::RespondOffer {
                transfer_id: full_id,
                decision,
            })
            .await?
            {
                ControlResponse::OfferResolved { .. } => {
                    println!(
                        "{}",
                        if trust {
                            "Accepted and added sender to Fleet."
                        } else {
                            "Accepted transfer."
                        }
                    );
                }
                ControlResponse::Error { message } => bail!("{message}"),
                _ => bail!("Unexpected daemon response"),
            }
        }
        Command::Decline { id } => {
            let full_id = resolve_pending_id(&id).await?;
            match server::send_control(ControlRequest::RespondOffer {
                transfer_id: full_id,
                decision: OfferDecision::Decline,
            })
            .await?
            {
                ControlResponse::OfferResolved { .. } => println!("Declined transfer."),
                ControlResponse::Error { message } => bail!("{message}"),
                _ => bail!("Unexpected daemon response"),
            }
        }
        Command::SetDefault { device, choice } => {
            let dest = choice.resolve().unwrap_or_default();
            Config::edit(|cfg| {
                cfg.defaults.insert(device.clone(), dest.clone());
                Ok(())
            })?;
            println!("Default destination for {device} → {}", dest.label());
        }
        Command::Rename { name } => {
            ferry::model::display_name(&name)?;
            Config::edit(|cfg| {
                cfg.name = name.trim().to_owned();
                Ok(())
            })?;
            notify_daemon_reload().await;
            println!("Renamed this device to {}", name.trim());
        }
        Command::Block { device_id } => {
            Config::edit(|cfg| {
                cfg.blocked_devices.insert(device_id.clone());
                Ok(())
            })?;
            println!("Blocked device {device_id}");
        }
        Command::Unblock { device_id } => {
            Config::edit(|cfg| {
                ensure!(
                    cfg.blocked_devices.remove(&device_id),
                    "Device {device_id} is not blocked"
                );
                Ok(())
            })?;
            println!("Unblocked device {device_id}");
        }
        Command::Status => {
            let identity = Identity::load_or_create()?;
            let cfg = Config::read()?;
            let fleet_str = cfg
                .fleet_key
                .as_deref()
                .and_then(|h| FleetKey::from_hex(h).ok())
                .map(|fk| {
                    format!(
                        "{} ({}) · {} · approver: {}",
                        cfg.effective_fleet_name(),
                        &fk.fleet_id()[..12],
                        if cfg.fleet_visible {
                            "visible"
                        } else {
                            "hidden"
                        },
                        if cfg.can_approve_joins { "on" } else { "off" }
                    )
                })
                .unwrap_or_else(|| "none (run 'ferry fleet create' or 'ferry join')".into());
            let daemon_running = expiry::active()?;
            println!("Device · {} ({})", cfg.name, &identity.device_id[..12]);
            println!("Fleet · {fleet_str}");
            println!(
                "Daemon · {}",
                if daemon_running {
                    format!("running (port {})", cfg.port)
                } else {
                    "stopped".into()
                }
            );
            println!("Policy · {}", cfg.policy.label());
            println!(
                "Inbox → {}",
                ferry::model::home()?.join("Ferry/Inbox").display()
            );
            for (name, path) in cfg.folders {
                println!("{name} → {}", path.display());
            }
            println!(
                "Temporary copies · {}",
                if daemon_running {
                    "enabled"
                } else {
                    "disabled"
                }
            );
        }
        Command::Doctor => doctor::run().await?,
        Command::Clean => expiry::sweep(expiry::now()?)?,
        Command::Daemon {
            port,
            bind,
            no_mdns,
        } => {
            let cfg = Config::read()?;
            let port = port.unwrap_or(cfg.port);
            let bind_addr: SocketAddr = format!("{bind}:{port}")
                .parse()
                .context("Invalid --bind address")?;
            let running = server::start_daemon(DaemonOptions {
                bind_addr,
                enable_mdns: !no_mdns,
                enable_control_sock: true,
            })
            .await?;
            eprintln!("ferry daemon listening on {}", running.addr);
            tokio::signal::ctrl_c().await?;
            let _ = running.shutdown.send(());
            let _ = running.handle.await;
        }
    }
    Ok(())
}

#[tokio::main]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    unsafe {
        if matches!(cli.command, Some(Command::Daemon { .. })) {
            // Never let a disconnected TCP/Unix client kill the background daemon with SIGPIPE.
            libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        } else {
            libc::signal(libc::SIGPIPE, libc::SIG_DFL);
        }
    }
    match run(cli.command).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ferry: {e:#}");
            ExitCode::FAILURE
        }
    }
}
