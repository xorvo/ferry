use crate::{
    client,
    crypto::{
        FleetKey, Identity, ct_eq_hex, derive_fleet_approve_key, derive_join_keys,
        encrypt_fleet_bundle, encrypt_fleet_key, join_safety_code, mac_join, new_ephemeral_x25519,
        random_hex, random_pin,
    },
    desktop,
    discovery::{self, MdnsAdvParams, MdnsAdvertiser},
    expiry,
    model::{
        Config, Destination, MAX_FOLDER_ITEMS, MAX_JSON_BYTES, MAX_TEXT_BYTES, PeerCache, Policy,
        control_socket_path, display_name, home, lock_file, platform_name, valid_filename,
        valid_rel_path,
    },
    protocol::{
        ActiveTransferProgress, CommitRequest, CommitResponse, ControlRequest, ControlResponse,
        DaemonStateSnapshot, ErrorResponse, FleetBundle, FleetJoinRequest,
        FleetJoinRequestResponse, FleetJoinStatusResponse, FleetPeerInfo, FleetPeersResponse,
        FleetPeersSyncRequest, InfoResponse, ItemUploadResponse, JoinFinishRequest,
        JoinFinishResponse, JoinStartRequest, JoinStartResponse, OfferDecision, OfferKind,
        OfferRequest, OfferResponse, PROTOCOL_VERSION, PendingJoinSummary, PendingOfferSummary,
        RecentReceived, TransferStatusResponse,
    },
    storage::{self, StagedFolderItem},
};
use anyhow::{Context, Result};
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{
    Method, Request, Response, StatusCode, body::Incoming, header::HeaderMap, server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::{self, Permissions},
    net::SocketAddr,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tempfile::{NamedTempFile, TempDir};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, BufWriter},
    net::{TcpListener, UnixListener},
    sync::oneshot,
};
use tokio_rustls::TlsAcceptor;
use x25519_dalek::PublicKey as X25519Public;

const MAX_AUTH_SKEW_SECS: u64 = 300;
const STAGING_TTL_SECS: u64 = 900;
const PENDING_TTL_SECS: u64 = 120;
const MAX_JOIN_FAILURES: u32 = 5;
const GUI_HEARTBEAT_TTL_SECS: u64 = 8;
const MAX_RECENT_RECEIVED: usize = 30;

enum PendingState {
    Pending,
    Accepted {
        upload_token: String,
        fleet_token: Option<String>,
    },
    Completed {
        clipboard: bool,
        saved_as: Option<String>,
        fleet_token: Option<String>,
    },
    Rejected,
}

struct PendingOffer {
    status_token: String,
    sender_device_id: String,
    offer: OfferRequest,
    summary: String,
    total_bytes: u64,
    item_count: usize,
    created: Instant,
    created_at: u64,
    expires_at: u64,
    state: PendingState,
}

enum StagedTarget {
    Files {
        dest_dir: PathBuf,
        items: Vec<StagedFileSlot>,
    },
    Folder {
        dest_dir: PathBuf,
        root_name: String,
        staging_dir: TempDir,
        items: Vec<StagedFolderSlot>,
    },
}

struct StagedFileSlot {
    requested: String,
    expected_size: u64,
    staged: Option<NamedTempFile>,
    sha256: Option<String>,
}

struct StagedFolderSlot {
    rel_path: String,
    expected_size: u64,
    staged_path: Option<PathBuf>,
    sha256: Option<String>,
}

const DISK_WRITE_BUFFER_BYTES: usize = 1024 * 1024;
const HTTP_MAX_BUF_BYTES: usize = 1024 * 1024;

struct TransferProgressTrack {
    completed_bytes: AtomicU64,
    current_item_bytes: AtomicU64,
    item_index: AtomicUsize,
    total_items: usize,
    total_bytes: u64,
    current_file: Mutex<String>,
    first_byte_at: Mutex<Option<Instant>>,
    speed_window: Mutex<(Instant, u64, u64)>,
}

impl TransferProgressTrack {
    fn new(initial_file: String, total_items: usize, total_bytes: u64) -> Self {
        Self {
            completed_bytes: AtomicU64::new(0),
            current_item_bytes: AtomicU64::new(0),
            item_index: AtomicUsize::new(0),
            total_items,
            total_bytes,
            current_file: Mutex::new(initial_file),
            first_byte_at: Mutex::new(None),
            speed_window: Mutex::new((Instant::now(), 0, 0)),
        }
    }

    fn begin_item(&self, index: usize, filename: String) {
        self.item_index.store(index, Ordering::Relaxed);
        self.current_item_bytes.store(0, Ordering::Relaxed);
        if let Ok(mut f) = self.current_file.lock() {
            *f = filename;
        }
        if let Ok(mut first) = self.first_byte_at.lock()
            && first.is_none()
        {
            let now = Instant::now();
            *first = Some(now);
            if let Ok(mut win) = self.speed_window.lock() {
                *win = (now, self.completed_bytes.load(Ordering::Relaxed), 0);
            }
        }
    }

    fn add_bytes(&self, n: u64) {
        self.current_item_bytes.fetch_add(n, Ordering::Relaxed);
    }

    fn finish_item(&self, size: u64) {
        self.completed_bytes.fetch_add(size, Ordering::Relaxed);
        self.current_item_bytes.store(0, Ordering::Relaxed);
    }

    fn abort_item(&self) {
        self.current_item_bytes.store(0, Ordering::Relaxed);
    }

    fn snapshot(&self, transfer_id: &str, sender_name: &str) -> ActiveTransferProgress {
        let bytes_received = (self.completed_bytes.load(Ordering::Relaxed)
            + self.current_item_bytes.load(Ordering::Relaxed))
        .min(self.total_bytes.max(1));
        let bytes_per_second = {
            let first = self.first_byte_at.lock().ok().and_then(|g| *g);
            if let Some(first_at) = first {
                let now = Instant::now();
                if let Ok(mut win) = self.speed_window.lock() {
                    let dt = now.duration_since(win.0).as_secs_f64();
                    if dt >= 0.35 {
                        let delta = bytes_received.saturating_sub(win.1);
                        let inst = (delta as f64 / dt) as u64;
                        win.2 = if win.2 == 0 {
                            inst
                        } else {
                            (win.2 * 3 + inst * 7) / 10
                        };
                        win.0 = now;
                        win.1 = bytes_received;
                    }
                    if win.2 > 0 {
                        win.2
                    } else {
                        let elapsed = first_at.elapsed().as_secs_f64().max(0.05);
                        (bytes_received as f64 / elapsed) as u64
                    }
                } else {
                    0
                }
            } else {
                0
            }
        };
        let current_file = self
            .current_file
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        ActiveTransferProgress {
            transfer_id: transfer_id.to_owned(),
            sender_name: sender_name.to_owned(),
            current_file,
            bytes_received,
            total_bytes: self.total_bytes,
            bytes_per_second,
            item_index: self.item_index.load(Ordering::Relaxed),
            total_items: self.total_items,
        }
    }
}

struct ActiveTransfer {
    upload_token: String,
    sender_name: String,
    destination: Destination,
    created: Instant,
    progress: Arc<TransferProgressTrack>,
    target: StagedTarget,
}

struct JoinSession {
    shared: [u8; 32],
    salt: [u8; 16],
    created: Instant,
}

struct ActiveInvite {
    pin: String,
    expires_at: u64,
    failures: u32,
    sessions: HashMap<String, JoinSession>,
}

enum PendingJoinState {
    Pending,
    Approved {
        server_ephemeral_pub: String,
        salt: String,
        nonce: String,
        ciphertext: String,
    },
    Rejected,
}

struct PendingJoinRequest {
    status_token: String,
    device_id: String,
    name: String,
    platform: String,
    client_ephemeral_pub: [u8; 32],
    safety_code: String,
    created: Instant,
    created_at: u64,
    expires_at: u64,
    state: PendingJoinState,
}

struct ServerState {
    identity: Identity,
    port: u16,
    transfers: Mutex<HashMap<String, ActiveTransfer>>,
    pending_offers: Mutex<HashMap<String, PendingOffer>>,
    pending_joins: Mutex<HashMap<String, PendingJoinRequest>>,
    recent_received: Mutex<Vec<RecentReceived>>,
    last_gui_poll: Mutex<Option<Instant>>,
    invite: Mutex<Option<ActiveInvite>>,
    mdns: Mutex<Option<MdnsAdvertiser>>,
}

impl ServerState {
    fn has_active_gui(&self) -> bool {
        self.last_gui_poll
            .lock()
            .ok()
            .and_then(|g| *g)
            .is_some_and(|t| t.elapsed() < Duration::from_secs(GUI_HEARTBEAT_TTL_SECS))
    }

    fn note_gui_poll(&self) {
        if let Ok(mut g) = self.last_gui_poll.lock() {
            *g = Some(Instant::now());
        }
    }

    fn notify_desktop(&self, title: &str, body: &str) {
        // On macOS, when Ferry.app (FerryBar) is actively polling the daemon,
        // it posts native UNUserNotificationCenter alerts with Ferry's app icon
        // and click-to-reveal-in-Finder. Skip osascript so clicking a banner
        // never opens Script Editor.
        if cfg!(target_os = "macos") && self.has_active_gui() {
            return;
        }
        desktop::notify(title, body);
    }

    fn record_received(&self, item: RecentReceived) {
        if let Ok(mut list) = self.recent_received.lock() {
            list.insert(0, item);
            list.truncate(MAX_RECENT_RECEIVED);
        }
    }

    fn is_inviting(&self) -> bool {
        let now = expiry::now().unwrap_or(0);
        let mut guard = self.invite.lock().expect("invite mutex");
        if let Some(inv) = guard.as_ref() {
            if inv.expires_at > now && inv.failures < MAX_JOIN_FAILURES {
                return true;
            }
            *guard = None;
            drop(guard);
            self.refresh_mdns();
        }
        false
    }

    fn refresh_mdns(&self) {
        if let Ok(cfg) = Config::read() {
            let fleet_prefix = cfg
                .fleet_key
                .as_deref()
                .and_then(|h| FleetKey::from_hex(h).ok())
                .map(|fk| fk.fleet_id_prefix());
            let inv = self
                .invite
                .lock()
                .ok()
                .and_then(|g| {
                    g.as_ref()
                        .map(|i| i.expires_at > expiry::now().unwrap_or(0))
                })
                .unwrap_or(false);
            if let Ok(mdns) = self.mdns.lock()
                && let Some(adv) = mdns.as_ref()
            {
                let fname = cfg.effective_fleet_name();
                adv.update(&MdnsAdvParams {
                    name: &cfg.name,
                    fleet_id_prefix: fleet_prefix.as_deref(),
                    fleet_name: fleet_prefix.as_ref().map(|_| fname.as_str()),
                    fleet_visible: cfg.fleet_visible,
                    can_approve_joins: cfg.can_approve_joins,
                    policy: cfg.policy,
                    inviting: inv,
                });
            }
        }
    }

    fn ensure_fleet_key(&self) -> Result<FleetKey> {
        let cfg = Config::read()?;
        if let Some(hex) = cfg.fleet_key.as_deref() {
            return FleetKey::from_hex(hex);
        }
        let fk = FleetKey::generate();
        Config::edit(|c| {
            if c.fleet_key.is_none() {
                c.fleet_key = Some(fk.to_hex());
            }
            Ok(())
        })?;
        self.refresh_mdns();
        let updated = Config::read()?;
        FleetKey::from_hex(
            updated
                .fleet_key
                .as_deref()
                .context("Fleet key missing after initialization")?,
        )
    }

    fn open_invite(&self, ttl_secs: u64) -> Result<(String, u64, String)> {
        let fk = self.ensure_fleet_key()?;
        let pin = random_pin();
        let expires_at = expiry::now()? + ttl_secs.clamp(30, 1800);
        {
            let mut guard = self.invite.lock().expect("invite mutex");
            *guard = Some(ActiveInvite {
                pin: pin.clone(),
                expires_at,
                failures: 0,
                sessions: HashMap::new(),
            });
        }
        self.refresh_mdns();
        Ok((pin, expires_at, fk.to_token()))
    }

    fn close_invite(&self) {
        {
            let mut guard = self.invite.lock().expect("invite mutex");
            *guard = None;
        }
        self.refresh_mdns();
    }

    fn cleanup_stale(&self) {
        let mut transfers = self.transfers.lock().expect("transfers mutex");
        transfers.retain(|_, t| t.created.elapsed() < Duration::from_secs(STAGING_TTL_SECS));
        drop(transfers);
        let mut pending = self.pending_offers.lock().expect("pending mutex");
        pending.retain(|_, p| p.created.elapsed() < Duration::from_secs(PENDING_TTL_SECS + 60));
        drop(pending);
        let mut pjoins = self.pending_joins.lock().expect("pending joins mutex");
        pjoins.retain(|_, p| p.created.elapsed() < Duration::from_secs(PENDING_TTL_SECS + 60));
        drop(pjoins);
        let _ = self.is_inviting();
    }

    fn snapshot(&self) -> Result<DaemonStateSnapshot> {
        let cfg = Config::read()?;
        let fk = cfg
            .fleet_key
            .as_deref()
            .and_then(|h| FleetKey::from_hex(h).ok());
        let now = expiry::now().unwrap_or(0);
        let (active_invite_pin, invite_expires_at) = {
            let mut guard = self.invite.lock().expect("invite mutex");
            if let Some(inv) = guard.as_ref() {
                if inv.expires_at > now && inv.failures < MAX_JOIN_FAILURES {
                    (Some(inv.pin.clone()), Some(inv.expires_at))
                } else {
                    *guard = None;
                    (None, None)
                }
            } else {
                (None, None)
            }
        };
        let pending_offers = {
            let guard = self.pending_offers.lock().expect("pending mutex");
            let mut list: Vec<PendingOfferSummary> = guard
                .iter()
                .filter(|(_, p)| matches!(p.state, PendingState::Pending) && p.expires_at > now)
                .map(|(id, p)| PendingOfferSummary {
                    transfer_id: id.clone(),
                    sender_device_id: p.sender_device_id.clone(),
                    sender_name: p.offer.sender_name.clone(),
                    kind: p.offer.kind,
                    summary: p.summary.clone(),
                    destination: p.offer.destination.label().to_owned(),
                    item_count: p.item_count,
                    total_bytes: p.total_bytes,
                    created_at: p.created_at,
                    expires_at: p.expires_at,
                })
                .collect();
            list.sort_by_key(|p| p.created_at);
            list
        };
        let pending_join_requests = {
            let guard = self.pending_joins.lock().expect("pending joins mutex");
            let mut list: Vec<PendingJoinSummary> = guard
                .iter()
                .filter(|(_, p)| matches!(p.state, PendingJoinState::Pending) && p.expires_at > now)
                .map(|(id, p)| PendingJoinSummary {
                    request_id: id.clone(),
                    device_id: p.device_id.clone(),
                    name: p.name.clone(),
                    platform: p.platform.clone(),
                    safety_code: p.safety_code.clone(),
                    created_at: p.created_at,
                    expires_at: p.expires_at,
                })
                .collect();
            list.sort_by_key(|p| p.created_at);
            list
        };
        let active_transfers = {
            let guard = self.transfers.lock().expect("transfers mutex");
            let mut list: Vec<(Instant, ActiveTransferProgress)> = guard
                .iter()
                .map(|(id, t)| (t.created, t.progress.snapshot(id, &t.sender_name)))
                .collect();
            list.sort_by_key(|(created, _)| *created);
            list.into_iter().map(|(_, p)| p).collect()
        };
        let recent_received = self.recent_received.lock().expect("recent mutex").clone();
        let local_ips = discovery::local_ipv4_addrs()
            .into_iter()
            .map(|ip| ip.to_string())
            .collect();
        let inbox_path = home()?.join("Ferry/Inbox").to_string_lossy().into_owned();
        let fleet_name = fk.as_ref().map(|_| cfg.effective_fleet_name());
        Ok(DaemonStateSnapshot {
            device_id: self.identity.device_id.clone(),
            name: cfg.name.clone(),
            port: self.port,
            policy: cfg.policy,
            fleet_id: fk.as_ref().map(FleetKey::fleet_id),
            fleet_name,
            fleet_visible: cfg.fleet_visible,
            can_approve_joins: cfg.can_approve_joins,
            fleet_token: fk.as_ref().map(FleetKey::to_token),
            active_invite_pin,
            invite_expires_at,
            local_ips,
            folders: cfg.folder_names(),
            inbox_path,
            pending_offers,
            pending_join_requests,
            active_transfers,
            recent_received,
        })
    }
}

pub struct DaemonOptions {
    pub bind_addr: SocketAddr,
    pub enable_mdns: bool,
    pub enable_control_sock: bool,
}

pub struct RunningDaemon {
    pub addr: SocketAddr,
    pub shutdown: oneshot::Sender<()>,
    pub handle: tokio::task::JoinHandle<Result<()>>,
}

pub async fn start_daemon(opts: DaemonOptions) -> Result<RunningDaemon> {
    let lock = lock_file("expiry.lock")?;
    lock.try_lock()
        .context("Ferry daemon is already running for this user")?;

    let identity = Identity::load_or_create()?;
    let cfg = Config::read()?;
    let tls_cfg = identity.server_tls_config()?;
    let acceptor = TlsAcceptor::from(tls_cfg);

    let listener = TcpListener::bind(opts.bind_addr)
        .await
        .with_context(|| format!("Could not bind Ferry listener on {}", opts.bind_addr))?;
    let local_addr = listener.local_addr()?;

    let mdns = if opts.enable_mdns {
        let fleet_prefix = cfg
            .fleet_key
            .as_deref()
            .and_then(|h| FleetKey::from_hex(h).ok())
            .map(|fk| fk.fleet_id_prefix());
        let fname = cfg.effective_fleet_name();
        match MdnsAdvertiser::start(
            &identity.device_id,
            local_addr.port(),
            &MdnsAdvParams {
                name: &cfg.name,
                fleet_id_prefix: fleet_prefix.as_deref(),
                fleet_name: fleet_prefix.as_ref().map(|_| fname.as_str()),
                fleet_visible: cfg.fleet_visible,
                can_approve_joins: cfg.can_approve_joins,
                policy: cfg.policy,
                inviting: false,
            },
        ) {
            Ok(adv) => Some(adv),
            Err(e) => {
                eprintln!("ferry: mDNS advertising unavailable ({e:#}); continuing without mDNS");
                None
            }
        }
    } else {
        None
    };

    let state = Arc::new(ServerState {
        identity,
        port: local_addr.port(),
        transfers: Mutex::new(HashMap::new()),
        pending_offers: Mutex::new(HashMap::new()),
        pending_joins: Mutex::new(HashMap::new()),
        recent_received: Mutex::new(Vec::new()),
        last_gui_poll: Mutex::new(None),
        invite: Mutex::new(None),
        mdns: Mutex::new(mdns),
    });

    // Control socket for CLI commands (`ferry invite`, `ferry status`, etc.)
    let control_sock = if opts.enable_control_sock {
        let path = control_socket_path()?;
        let _ = fs::remove_file(&path);
        let unix = UnixListener::bind(&path)?;
        let _ = fs::set_permissions(&path, Permissions::from_mode(0o600));
        let st = state.clone();
        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = unix.accept().await else {
                    break;
                };
                let st2 = st.clone();
                tokio::spawn(async move {
                    let _ = handle_control(stream, st2).await;
                });
            }
        });
        Some(path)
    } else {
        None
    };

    // Initial expiry sweep + 30s periodic maintenance loop
    let _ = expiry::sweep(expiry::now().unwrap_or(0));
    let maint_state = state.clone();
    let maint_task = tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(30));
        loop {
            interval.tick().await;
            if let Ok(now) = expiry::now()
                && let Err(e) = expiry::sweep(now)
            {
                eprintln!("ferry: expiry sweep error: {e:#}");
            }
            maint_state.cleanup_stale();
        }
    });

    let (tx, mut rx) = oneshot::channel::<()>();
    let serve_state = state.clone();
    let handle = tokio::spawn(async move {
        // Keep the exclusive lock alive for the full lifetime of the daemon task.
        let _lock_guard = lock;
        loop {
            tokio::select! {
                _ = &mut rx => break,
                accepted = listener.accept() => {
                    let Ok((tcp, _peer)) = accepted else { continue };
                    let _ = tcp.set_nodelay(true);
                    let acceptor = acceptor.clone();
                    let st = serve_state.clone();
                    tokio::spawn(async move {
                        let Ok(tls) = acceptor.accept(tcp).await else { return };
                        let svc = service_fn(move |req| {
                            let st = st.clone();
                            async move { Ok::<_, std::convert::Infallible>(route(req, st).await) }
                        });
                        let _ = http1::Builder::new()
                            .keep_alive(true)
                            .max_buf_size(HTTP_MAX_BUF_BYTES)
                            .serve_connection(TokioIo::new(tls), svc)
                            .await;
                    });
                }
            }
        }
        maint_task.abort();
        if let Some(p) = control_sock {
            let _ = fs::remove_file(p);
        }
        if let Ok(mut mdns) = serve_state.mdns.lock()
            && let Some(adv) = mdns.take()
        {
            adv.stop();
        }
        Ok(())
    });

    Ok(RunningDaemon {
        addr: local_addr,
        shutdown: tx,
        handle,
    })
}

async fn handle_control(stream: tokio::net::UnixStream, state: Arc<ServerState>) -> Result<()> {
    let (r, mut w) = stream.into_split();
    let mut reader = BufReader::new(r);
    let mut line = String::new();
    reader.read_line(&mut line).await?;
    if line.trim().is_empty() {
        return Ok(());
    }
    let resp = match serde_json::from_str::<ControlRequest>(&line) {
        Ok(ControlRequest::Ping) => ControlResponse::Ok {
            port: state.port,
            device_id: state.identity.device_id.clone(),
        },
        Ok(ControlRequest::OpenInvite { ttl_secs }) => match state.open_invite(ttl_secs) {
            Ok((pin, expires_at, fleet_token)) => ControlResponse::InviteOpened {
                pin,
                expires_at,
                port: state.port,
                fleet_token: Some(fleet_token),
            },
            Err(e) => ControlResponse::Error {
                message: format!("{e:#}"),
            },
        },
        Ok(ControlRequest::CloseInvite) => {
            state.close_invite();
            ControlResponse::Ok {
                port: state.port,
                device_id: state.identity.device_id.clone(),
            }
        }
        Ok(ControlRequest::Reload) => {
            state.refresh_mdns();
            ControlResponse::Ok {
                port: state.port,
                device_id: state.identity.device_id.clone(),
            }
        }
        Ok(ControlRequest::GetState { gui_client }) => {
            if gui_client {
                state.note_gui_poll();
            }
            match state.snapshot() {
                Ok(snap) => ControlResponse::State(Box::new(snap)),
                Err(e) => ControlResponse::Error {
                    message: format!("{e:#}"),
                },
            }
        }
        Ok(ControlRequest::RespondOffer {
            transfer_id,
            decision,
        }) => match resolve_pending_offer(&state, &transfer_id, decision) {
            Ok(()) => ControlResponse::OfferResolved {
                transfer_id,
                decision,
            },
            Err(e) => ControlResponse::Error {
                message: format!("{e:#}"),
            },
        },
        Ok(ControlRequest::RespondJoinRequest {
            request_id,
            approve,
        }) => match resolve_pending_join(&state, &request_id, approve) {
            Ok(()) => ControlResponse::Ok {
                port: state.port,
                device_id: state.identity.device_id.clone(),
            },
            Err(e) => ControlResponse::Error {
                message: format!("{e:#}"),
            },
        },
        Ok(ControlRequest::UpdateFleetConfig {
            fleet_name,
            fleet_visible,
            can_approve_joins,
            create_if_missing,
        }) => {
            let res = Config::edit(|c| {
                if create_if_missing && c.fleet_key.is_none() {
                    c.fleet_key = Some(FleetKey::generate().to_hex());
                }
                if let Some(ref name) = fleet_name {
                    display_name(name)?;
                    c.fleet_name = Some(name.trim().to_owned());
                }
                if let Some(vis) = fleet_visible {
                    c.fleet_visible = vis;
                }
                if let Some(can) = can_approve_joins {
                    c.can_approve_joins = can;
                }
                Ok(())
            });
            match res {
                Ok(_) => {
                    state.refresh_mdns();
                    ControlResponse::Ok {
                        port: state.port,
                        device_id: state.identity.device_id.clone(),
                    }
                }
                Err(e) => ControlResponse::Error {
                    message: format!("{e:#}"),
                },
            }
        }
        Ok(ControlRequest::SetPolicy { policy }) => {
            match Config::edit(|c| {
                c.policy = policy;
                Ok(())
            }) {
                Ok(_) => {
                    state.refresh_mdns();
                    ControlResponse::Ok {
                        port: state.port,
                        device_id: state.identity.device_id.clone(),
                    }
                }
                Err(e) => ControlResponse::Error {
                    message: format!("{e:#}"),
                },
            }
        }
        Err(e) => ControlResponse::Error {
            message: format!("Invalid control request: {e}"),
        },
    };
    let mut out = serde_json::to_vec(&resp)?;
    out.push(b'\n');
    w.write_all(&out).await?;
    w.flush().await?;
    Ok(())
}

pub async fn send_control(req: ControlRequest) -> Result<ControlResponse> {
    let path = control_socket_path()?;
    let mut stream = tokio::net::UnixStream::connect(&path)
        .await
        .context("Ferry daemon is not running (could not connect to control socket)")?;
    let mut payload = serde_json::to_vec(&req)?;
    payload.push(b'\n');
    stream.write_all(&payload).await?;
    stream.flush().await?;
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).await?;
    Ok(serde_json::from_str(&line)?)
}

fn json_resp<T: serde::Serialize>(status: StatusCode, val: &T) -> Response<Full<Bytes>> {
    let body = serde_json::to_vec(val).unwrap_or_else(|_| b"{}".to_vec());
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Full::new(Bytes::from(body)))
        .expect("valid response")
}

fn err_resp(status: StatusCode, msg: impl Into<String>) -> Response<Full<Bytes>> {
    json_resp(status, &ErrorResponse { error: msg.into() })
}

async fn read_json_body<T: serde::de::DeserializeOwned>(
    body: Incoming,
) -> std::result::Result<T, Response<Full<Bytes>>> {
    let mut buf = Vec::new();
    let mut body = body;
    while let Some(frame) = body.frame().await {
        let frame = match frame {
            Ok(f) => f,
            Err(e) => {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    format!("Read error: {e}"),
                ));
            }
        };
        if let Ok(data) = frame.into_data() {
            if buf.len() + data.len() > MAX_JSON_BYTES {
                return Err(err_resp(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "JSON payload too large",
                ));
            }
            buf.extend_from_slice(&data);
        }
    }
    serde_json::from_slice(&buf)
        .map_err(|e| err_resp(StatusCode::BAD_REQUEST, format!("Invalid JSON: {e}")))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AuthTrust {
    Fleet,
    Unauthenticated,
}

fn verify_request_trust(
    state: &ServerState,
    cfg: &Config,
    method: &Method,
    path: &str,
    headers: &HeaderMap,
) -> std::result::Result<AuthTrust, Response<Full<Bytes>>> {
    let device_id = headers
        .get("x-ferry-device-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !device_id.is_empty() && cfg.blocked_devices.contains(device_id) {
        return Err(err_resp(
            StatusCode::FORBIDDEN,
            "This device is blocked by the receiver",
        ));
    }

    let Some(fk_hex) = cfg.fleet_key.as_deref() else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let Ok(fk) = FleetKey::from_hex(fk_hex) else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let Some(auth_hex) = headers.get("x-ferry-auth").and_then(|v| v.to_str().ok()) else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let Some(ts_str) = headers
        .get("x-ferry-timestamp")
        .and_then(|v| v.to_str().ok())
    else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let Some(nonce) = headers.get("x-ferry-nonce").and_then(|v| v.to_str().ok()) else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let Ok(ts) = ts_str.parse::<u64>() else {
        return Ok(AuthTrust::Unauthenticated);
    };
    let now = expiry::now().unwrap_or(0);
    if now.abs_diff(ts) > MAX_AUTH_SKEW_SECS {
        return Err(err_resp(
            StatusCode::UNAUTHORIZED,
            "Clock skew too large between sender and receiver",
        ));
    }
    if fk.verify_client_auth(
        &state.identity.cert_fp,
        method.as_str(),
        path,
        device_id,
        ts,
        nonce,
        auth_hex,
    ) {
        Ok(AuthTrust::Fleet)
    } else {
        Ok(AuthTrust::Unauthenticated)
    }
}

fn summarize_offer(offer: &OfferRequest) -> (String, u64, usize) {
    match offer.kind {
        OfferKind::Text => {
            let text = offer.text.as_deref().unwrap_or("");
            let preview: String = text.lines().next().unwrap_or("").chars().take(60).collect();
            let label = if preview.is_empty() {
                format!("Text ({})", client::human_bytes(text.len() as u64))
            } else {
                format!("“{preview}”")
            };
            (label, text.len() as u64, 1)
        }
        OfferKind::Files => {
            let total: u64 = offer.items.iter().map(|i| i.size).sum();
            let label = if offer.items.len() == 1 {
                format!("{} ({})", offer.items[0].path, client::human_bytes(total))
            } else if let Some(first) = offer.items.first() {
                format!(
                    "{} + {} more ({})",
                    first.path,
                    offer.items.len() - 1,
                    client::human_bytes(total)
                )
            } else {
                "Files".into()
            };
            (label, total, offer.items.len())
        }
        OfferKind::Folder => {
            let total: u64 = offer.items.iter().map(|i| i.size).sum();
            let root = offer.root_name.as_deref().unwrap_or("Folder");
            (
                format!(
                    "{root}/ ({} files, {})",
                    offer.items.len(),
                    client::human_bytes(total)
                ),
                total,
                offer.items.len(),
            )
        }
    }
}

fn validate_offer_payload(
    cfg: &Config,
    offer: &OfferRequest,
) -> std::result::Result<(), Response<Full<Bytes>>> {
    match &offer.destination {
        Destination::Folder(label) => {
            if let Err(e) = cfg.destination_dir(label) {
                return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
            }
        }
        Destination::Temporary(_) => {
            if let Err(e) = expiry::directory() {
                return Err(err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("{e:#}"),
                ));
            }
        }
    }
    match offer.kind {
        OfferKind::Text => {
            let Some(ref text) = offer.text else {
                return Err(err_resp(StatusCode::BAD_REQUEST, "Missing text payload"));
            };
            if text.len() > MAX_TEXT_BYTES {
                return Err(err_resp(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "Text exceeds 1 MiB limit",
                ));
            }
        }
        OfferKind::Files => {
            if offer.items.is_empty() || offer.items.len() > MAX_FOLDER_ITEMS {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Invalid file count in offer",
                ));
            }
            for item in &offer.items {
                if let Err(e) = valid_filename(&item.path) {
                    return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
                }
            }
        }
        OfferKind::Folder => {
            let Some(ref root_name) = offer.root_name else {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Missing root_name for folder",
                ));
            };
            if let Err(e) = valid_filename(root_name) {
                return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
            }
            if offer.items.len() > MAX_FOLDER_ITEMS {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Folder has too many files",
                ));
            }
            for empty_rel in &offer.empty_dirs {
                if let Err(e) = valid_rel_path(empty_rel) {
                    return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
                }
            }
            for item in &offer.items {
                if let Err(e) = valid_rel_path(&item.path) {
                    return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
                }
            }
        }
    }
    Ok(())
}

fn handle_pending_offer(
    state: Arc<ServerState>,
    cfg: &Config,
    sender_device_id: String,
    offer: OfferRequest,
) -> Response<Full<Bytes>> {
    if let Err(r) = validate_offer_payload(cfg, &offer) {
        return r;
    }
    let transfer_id = random_hex(16);
    let status_token = random_hex(16);
    let (summary, total_bytes, item_count) = summarize_offer(&offer);
    let now = expiry::now().unwrap_or(0);
    let sender_name = offer.sender_name.clone();
    let summary_for_prompt = summary.clone();
    {
        let mut pending = state.pending_offers.lock().expect("pending mutex");
        pending.insert(
            transfer_id.clone(),
            PendingOffer {
                status_token: status_token.clone(),
                sender_device_id,
                offer,
                summary,
                total_bytes,
                item_count,
                created: Instant::now(),
                created_at: now,
                expires_at: now + PENDING_TTL_SECS,
                state: PendingState::Pending,
            },
        );
    }

    // If no Menu Bar / tray GUI is actively polling, fall back to a native desktop prompt
    if !state.has_active_gui() && desktop::has_gui_session() {
        let st_clone = state.clone();
        let tid_clone = transfer_id.clone();
        tokio::task::spawn_blocking(move || {
            if let Some(decision) =
                desktop::prompt_incoming_offer(&sender_name, &summary_for_prompt)
            {
                let _ = resolve_pending_offer(&st_clone, &tid_clone, decision);
            }
        });
    } else if state.has_active_gui() {
        state.notify_desktop(
            &format!("Ferry · From {sender_name}"),
            &format!("{summary_for_prompt} — open Ferry in menu bar to accept"),
        );
    }

    json_resp(
        StatusCode::OK,
        &OfferResponse::Pending {
            transfer_id,
            poll_after_ms: 500,
            status_token: Some(status_token),
        },
    )
}

fn accept_offer_into_transfer(
    state: &ServerState,
    cfg: &Config,
    transfer_id: String,
    offer: OfferRequest,
) -> std::result::Result<OfferResponse, Response<Full<Bytes>>> {
    let (dest_dir, lifetime) = match &offer.destination {
        Destination::Folder(label) => match cfg.destination_dir(label) {
            Ok(d) => (d, None),
            Err(e) => return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}"))),
        },
        Destination::Temporary(lt) => match expiry::directory() {
            Ok(d) => (d, Some(*lt)),
            Err(e) => {
                return Err(err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("{e:#}"),
                ));
            }
        },
    };

    match offer.kind {
        OfferKind::Text => {
            let Some(text) = offer.text else {
                return Err(err_resp(StatusCode::BAD_REQUEST, "Missing text payload"));
            };
            if text.len() > MAX_TEXT_BYTES {
                return Err(err_resp(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "Text exceeds 1 MiB limit",
                ));
            }
            let copied = desktop::write_clipboard(&text);
            let mut saved_as = None;
            let mut saved_path = None;
            if offer.save || !copied {
                let expires = lifetime.and_then(|lt| expiry::now().ok().map(|n| n + lt.seconds()));
                match storage::save_text_file(&dest_dir, &text, expires) {
                    Ok(saved) => {
                        saved_path = Some(
                            dest_dir
                                .join(&saved.saved_as)
                                .to_string_lossy()
                                .into_owned(),
                        );
                        saved_as = Some(saved.saved_as);
                    }
                    Err(e) => {
                        return Err(err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Could not save text: {e:#}"),
                        ));
                    }
                }
            }
            let preview: String = text.lines().next().unwrap_or("").chars().take(80).collect();
            let note_body = if copied {
                format!("From {} (copied): {preview}", offer.sender_name)
            } else if let Some(ref f) = saved_as {
                format!("From {} → {f}: {preview}", offer.sender_name)
            } else {
                format!("From {}: {preview}", offer.sender_name)
            };
            state.notify_desktop("Ferry · Text received", &note_body);
            state.record_received(RecentReceived {
                id: random_hex(8),
                timestamp: expiry::now().unwrap_or(0),
                sender_name: offer.sender_name,
                kind: OfferKind::Text,
                title: if preview.is_empty() {
                    "Text snippet".into()
                } else {
                    preview
                },
                path: saved_path,
                size: text.len() as u64,
                destination: offer.destination.label().to_owned(),
            });
            Ok(OfferResponse::Completed {
                clipboard: copied,
                saved_as,
            })
        }
        OfferKind::Files => {
            if offer.items.is_empty() || offer.items.len() > MAX_FOLDER_ITEMS {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Invalid file count in offer",
                ));
            }
            let mut slots = Vec::with_capacity(offer.items.len());
            for item in &offer.items {
                if let Err(e) = valid_filename(&item.path) {
                    return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
                }
                slots.push(StagedFileSlot {
                    requested: item.path.clone(),
                    expected_size: item.size,
                    staged: None,
                    sha256: None,
                });
            }
            let total_bytes: u64 = slots.iter().map(|s| s.expected_size).sum();
            let initial_file = slots
                .first()
                .map(|s| s.requested.clone())
                .unwrap_or_default();
            let progress = Arc::new(TransferProgressTrack::new(
                initial_file,
                slots.len(),
                total_bytes,
            ));
            let upload_token = random_hex(16);
            let transfer = ActiveTransfer {
                upload_token: upload_token.clone(),
                sender_name: offer.sender_name,
                destination: offer.destination,
                created: Instant::now(),
                progress,
                target: StagedTarget::Files {
                    dest_dir,
                    items: slots,
                },
            };
            state
                .transfers
                .lock()
                .expect("transfers mutex")
                .insert(transfer_id.clone(), transfer);
            Ok(OfferResponse::Accepted {
                transfer_id,
                upload_token,
            })
        }
        OfferKind::Folder => {
            let Some(root_name) = offer.root_name else {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Missing root_name for folder",
                ));
            };
            if let Err(e) = valid_filename(&root_name) {
                return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
            }
            if offer.items.len() > MAX_FOLDER_ITEMS {
                return Err(err_resp(
                    StatusCode::BAD_REQUEST,
                    "Folder has too many files",
                ));
            }
            let staging_dir = match tempfile::Builder::new()
                .prefix(".ferry-dir-")
                .tempdir_in(&dest_dir)
            {
                Ok(d) => d,
                Err(e) => {
                    return Err(err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create folder staging dir: {e}"),
                    ));
                }
            };
            for empty_rel in &offer.empty_dirs {
                let rel_pb = match valid_rel_path(empty_rel) {
                    Ok(p) => p,
                    Err(e) => return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}"))),
                };
                if let Err(e) = fs::create_dir_all(staging_dir.path().join(rel_pb)) {
                    return Err(err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create subdirectory: {e}"),
                    ));
                }
            }
            let mut slots = Vec::with_capacity(offer.items.len());
            for item in &offer.items {
                if let Err(e) = valid_rel_path(&item.path) {
                    return Err(err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")));
                }
                slots.push(StagedFolderSlot {
                    rel_path: item.path.clone(),
                    expected_size: item.size,
                    staged_path: None,
                    sha256: None,
                });
            }
            let total_bytes: u64 = slots.iter().map(|s| s.expected_size).sum();
            let initial_file = slots
                .first()
                .map(|s| s.rel_path.clone())
                .unwrap_or_else(|| root_name.clone());
            let progress = Arc::new(TransferProgressTrack::new(
                initial_file,
                slots.len(),
                total_bytes,
            ));
            let upload_token = random_hex(16);
            let transfer = ActiveTransfer {
                upload_token: upload_token.clone(),
                sender_name: offer.sender_name,
                destination: offer.destination,
                created: Instant::now(),
                progress,
                target: StagedTarget::Folder {
                    dest_dir,
                    root_name,
                    staging_dir,
                    items: slots,
                },
            };
            state
                .transfers
                .lock()
                .expect("transfers mutex")
                .insert(transfer_id.clone(), transfer);
            Ok(OfferResponse::Accepted {
                transfer_id,
                upload_token,
            })
        }
    }
}

fn resolve_pending_offer(
    state: &ServerState,
    transfer_id: &str,
    decision: OfferDecision,
) -> Result<()> {
    let offer_clone = {
        let mut pending = state.pending_offers.lock().expect("pending mutex");
        let Some(entry) = pending.get_mut(transfer_id) else {
            anyhow::bail!("Unknown or expired transfer {transfer_id}");
        };
        if !matches!(entry.state, PendingState::Pending) {
            return Ok(());
        }
        if decision == OfferDecision::Decline {
            entry.state = PendingState::Rejected;
            return Ok(());
        }
        entry.offer.clone()
    };

    let fleet_token = if decision == OfferDecision::AcceptAndTrust {
        Some(state.ensure_fleet_key()?.to_token())
    } else {
        None
    };

    let cfg = Config::read()?;
    let next_state =
        match accept_offer_into_transfer(state, &cfg, transfer_id.to_owned(), offer_clone) {
            Ok(OfferResponse::Accepted { upload_token, .. }) => PendingState::Accepted {
                upload_token,
                fleet_token,
            },
            Ok(OfferResponse::Completed {
                clipboard,
                saved_as,
            }) => PendingState::Completed {
                clipboard,
                saved_as,
                fleet_token,
            },
            Ok(OfferResponse::Pending { .. }) | Err(_) => PendingState::Rejected,
        };

    let mut pending = state.pending_offers.lock().expect("pending mutex");
    if let Some(entry) = pending.get_mut(transfer_id)
        && matches!(entry.state, PendingState::Pending)
    {
        entry.state = next_state;
    }
    Ok(())
}

async fn route(req: Request<Incoming>, state: Arc<ServerState>) -> Response<Full<Bytes>> {
    let method = req.method().clone();
    let path = req.uri().path().to_owned();
    let query = req.uri().query().map(ToOwned::to_owned);
    let headers = req.headers().clone();

    let cfg = match Config::read() {
        Ok(c) => c,
        Err(e) => {
            return err_resp(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("Config error: {e}"),
            );
        }
    };

    if method == Method::GET && path == "/v2/info" {
        return handle_info(&state, &cfg, query.as_deref());
    }
    if method == Method::POST && path == "/v2/join/start" {
        let req_body: JoinStartRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        return handle_join_start(&state, req_body);
    }
    if method == Method::POST && path == "/v2/join/finish" {
        let req_body: JoinFinishRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        return handle_join_finish(&state, &cfg, req_body);
    }
    if method == Method::POST && path == "/v2/fleet/join-request" {
        let req_body: FleetJoinRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        return handle_fleet_join_request(state.clone(), &cfg, req_body);
    }
    if let Some(rest) = path.strip_prefix("/v2/fleet/join-request/") {
        let parts: Vec<&str> = rest.split('/').collect();
        match (method.clone(), parts.as_slice()) {
            (Method::GET, [req_id, "status"]) => {
                return handle_fleet_join_status(&state, req_id, &headers);
            }
            (Method::DELETE, [req_id]) => {
                return handle_fleet_join_cancel(&state, req_id, &headers);
            }
            _ => {}
        }
    }

    let trust = match verify_request_trust(&state, &cfg, &method, &path, &headers) {
        Ok(t) => t,
        Err(r) => return r,
    };

    if method == Method::GET && path == "/v2/fleet/peers" {
        if trust != AuthTrust::Fleet {
            return err_resp(StatusCode::FORBIDDEN, "Fleet authentication required");
        }
        return handle_fleet_peers(&state, &cfg);
    }

    if method == Method::POST && path == "/v2/fleet/peers" {
        if trust != AuthTrust::Fleet {
            return err_resp(StatusCode::FORBIDDEN, "Fleet authentication required");
        }
        let sync_req: FleetPeersSyncRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        let sender_id = headers
            .get("x-ferry-device-id")
            .and_then(|v| v.to_str().ok())
            .filter(|s| !s.is_empty());
        let now = expiry::now().unwrap_or(0);
        let _ = PeerCache::merge_fleet_peers(
            &state.identity.device_id,
            &sync_req.peers,
            now,
            sender_id,
        );
        return handle_fleet_peers(&state, &cfg);
    }

    if method == Method::POST && path == "/v2/offers" {
        let offer: OfferRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        let sender_device_id = headers
            .get("x-ferry-device-id")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_owned();
        return match (cfg.policy, trust) {
            (_, AuthTrust::Fleet) | (Policy::Open, AuthTrust::Unauthenticated) => {
                handle_offer(&state, &cfg, offer)
            }
            (Policy::Ask, AuthTrust::Unauthenticated) => {
                handle_pending_offer(state.clone(), &cfg, sender_device_id, offer)
            }
            (Policy::FleetOnly, AuthTrust::Unauthenticated) => err_resp(
                StatusCode::FORBIDDEN,
                "This device only accepts Fleet devices. Join its Fleet or switch its receive policy to Ask.",
            ),
        };
    }

    if let Some(rest) = path.strip_prefix("/v2/transfers/") {
        let parts: Vec<&str> = rest.split('/').collect();
        match (method, parts.as_slice()) {
            (Method::GET, [transfer_id, "status"]) => {
                return handle_transfer_status(&state, transfer_id, &headers);
            }
            (Method::PUT, [transfer_id, "items", index_str]) => {
                let Ok(index) = index_str.parse::<usize>() else {
                    return err_resp(StatusCode::BAD_REQUEST, "Invalid item index");
                };
                return handle_upload_item(state, transfer_id, index, &headers, req.into_body())
                    .await;
            }
            (Method::POST, [transfer_id, "commit"]) => {
                let commit_req: CommitRequest = match read_json_body(req.into_body()).await {
                    Ok(v) => v,
                    Err(r) => return r,
                };
                return handle_commit(&state, transfer_id, &headers, commit_req);
            }
            (Method::DELETE, [transfer_id]) => {
                return handle_cancel(&state, transfer_id, &headers);
            }
            _ => {}
        }
    }

    err_resp(StatusCode::NOT_FOUND, "Unknown Ferry endpoint")
}

fn handle_info(state: &ServerState, cfg: &Config, query: Option<&str>) -> Response<Full<Bytes>> {
    let nonce = query.and_then(|q| {
        q.split('&')
            .filter_map(|p| p.split_once('='))
            .find(|(k, _)| *k == "nonce")
            .map(|(_, v)| v)
    });
    let fk = cfg
        .fleet_key
        .as_deref()
        .and_then(|h| FleetKey::from_hex(h).ok());
    let server_proof = match (fk.as_ref(), nonce) {
        (Some(fk), Some(n)) if (1..=128).contains(&n.len()) => {
            Some(fk.server_proof(&state.identity.cert_fp, &state.identity.device_id, n))
        }
        _ => None,
    };
    let has_fleet = fk.is_some();
    let visible = has_fleet && cfg.fleet_visible;
    let ips: Vec<String> = discovery::local_ipv4_addrs()
        .into_iter()
        .map(|ip| ip.to_string())
        .collect();
    let info = InfoResponse {
        version: PROTOCOL_VERSION,
        device_id: state.identity.device_id.clone(),
        name: cfg.name.clone(),
        platform: platform_name().to_owned(),
        cert_fp: state.identity.cert_fp.clone(),
        fleet_id: if visible || server_proof.is_some() {
            fk.map(|k| k.fleet_id())
        } else {
            None
        },
        fleet_name: if visible {
            Some(cfg.effective_fleet_name())
        } else {
            None
        },
        fleet_visible: visible,
        can_approve_joins: visible && cfg.can_approve_joins,
        ips,
        folders: cfg.folder_names(),
        temporary: true, // daemon itself runs the expiry loop
        policy: cfg.policy,
        inviting: state.is_inviting(),
        server_proof,
    };
    json_resp(StatusCode::OK, &info)
}

fn collect_known_fleet_peers(state: &ServerState, cfg: &Config) -> Vec<FleetPeerInfo> {
    let mut list = Vec::new();
    let self_endpoints: Vec<String> = discovery::local_ipv4_addrs()
        .into_iter()
        .map(|ip| format!("{ip}:{}", state.port))
        .collect();
    list.push(FleetPeerInfo {
        device_id: state.identity.device_id.clone(),
        name: cfg.name.clone(),
        platform: platform_name().to_owned(),
        endpoints: self_endpoints,
    });
    if let Ok(cache) = PeerCache::read() {
        for peer in cache.peers.into_values() {
            if peer.device_id == state.identity.device_id {
                continue;
            }
            list.push(FleetPeerInfo {
                device_id: peer.device_id,
                name: peer.name,
                platform: peer.platform,
                endpoints: peer.addrs.into_iter().map(|a| a.to_string()).collect(),
            });
        }
    }
    list
}

fn handle_fleet_peers(state: &ServerState, cfg: &Config) -> Response<Full<Bytes>> {
    json_resp(
        StatusCode::OK,
        &FleetPeersResponse {
            fleet_name: cfg.effective_fleet_name(),
            fleet_visible: cfg.fleet_visible,
            peers: collect_known_fleet_peers(state, cfg),
        },
    )
}

fn handle_fleet_join_request(
    state: Arc<ServerState>,
    cfg: &Config,
    req: FleetJoinRequest,
) -> Response<Full<Bytes>> {
    let Some(fk_hex) = cfg.fleet_key.as_deref() else {
        return err_resp(
            StatusCode::FORBIDDEN,
            "This device does not belong to a Fleet yet",
        );
    };
    let Ok(fk) = FleetKey::from_hex(fk_hex) else {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "Invalid fleet key");
    };
    if !cfg.fleet_visible || !cfg.can_approve_joins {
        return err_resp(
            StatusCode::FORBIDDEN,
            "This device does not accept Fleet join requests",
        );
    }
    if cfg.blocked_devices.contains(&req.device_id) {
        return err_resp(StatusCode::FORBIDDEN, "This device is blocked");
    }
    let Ok(pub_bytes) = hex::decode(&req.client_ephemeral_pub) else {
        return err_resp(StatusCode::BAD_REQUEST, "Invalid client ephemeral key");
    };
    if pub_bytes.len() != 32 {
        return err_resp(StatusCode::BAD_REQUEST, "Invalid client key length");
    }
    let mut client_pub = [0u8; 32];
    client_pub.copy_from_slice(&pub_bytes);

    let request_id = if req.request_id.len() >= 8 && req.request_id.len() <= 64 {
        req.request_id.clone()
    } else {
        random_hex(16)
    };
    let status_token = random_hex(16);
    let safety_code = join_safety_code(&req.client_ephemeral_pub, &fk.fleet_id());
    let now = expiry::now().unwrap_or(0);
    let fleet_name = cfg.effective_fleet_name();
    let req_name = req.name.clone();
    let req_platform = req.platform.clone();
    let code_for_prompt = safety_code.clone();

    {
        let mut guard = state.pending_joins.lock().expect("pending joins mutex");
        guard.insert(
            request_id.clone(),
            PendingJoinRequest {
                status_token: status_token.clone(),
                device_id: req.device_id,
                name: req.name,
                platform: req.platform,
                client_ephemeral_pub: client_pub,
                safety_code: safety_code.clone(),
                created: Instant::now(),
                created_at: now,
                expires_at: now + PENDING_TTL_SECS,
                state: PendingJoinState::Pending,
            },
        );
    }

    if !state.has_active_gui() && desktop::has_gui_session() {
        let st_clone = state.clone();
        let rid_clone = request_id.clone();
        tokio::task::spawn_blocking(move || {
            if let Some(approve) = desktop::prompt_fleet_join_request(
                &req_name,
                &req_platform,
                &fleet_name,
                &code_for_prompt,
            ) {
                let _ = resolve_pending_join(&st_clone, &rid_clone, approve);
            }
        });
    } else if state.has_active_gui() {
        state.notify_desktop(
            &format!("Ferry Fleet · {req_name}"),
            &format!("Wants to join \"{fleet_name}\" (code {code_for_prompt})"),
        );
    }

    json_resp(
        StatusCode::OK,
        &FleetJoinRequestResponse {
            status: "pending".into(),
            request_id,
            status_token,
            safety_code,
            poll_after_ms: 500,
        },
    )
}

fn resolve_pending_join(state: &ServerState, request_id: &str, approve: bool) -> Result<()> {
    let client_pub = {
        let mut guard = state.pending_joins.lock().expect("pending joins mutex");
        let Some(entry) = guard.get_mut(request_id) else {
            anyhow::bail!("Unknown or expired join request {request_id}");
        };
        if !matches!(entry.state, PendingJoinState::Pending) {
            return Ok(());
        }
        if !approve {
            entry.state = PendingJoinState::Rejected;
            return Ok(());
        }
        entry.client_ephemeral_pub
    };

    let cfg = Config::read()?;
    let fk_hex = cfg
        .fleet_key
        .as_deref()
        .context("Fleet key unavailable on approver")?;
    let _ = FleetKey::from_hex(fk_hex)?;

    let bundle = FleetBundle {
        fleet_key_hex: fk_hex.to_owned(),
        fleet_name: cfg.effective_fleet_name(),
        fleet_visible: cfg.fleet_visible,
        known_peers: collect_known_fleet_peers(state, &cfg),
    };
    let plaintext = serde_json::to_vec(&bundle)?;

    let (server_secret, server_pub) = new_ephemeral_x25519();
    let salt_hex = random_hex(16);
    let salt = hex::decode(&salt_hex)?;
    let shared = server_secret
        .diffie_hellman(&X25519Public::from(client_pub))
        .to_bytes();
    let aead_key = derive_fleet_approve_key(&shared, &salt, &state.identity.cert_fp, request_id)?;
    let (nonce, ciphertext) =
        encrypt_fleet_bundle(&aead_key, &plaintext, &state.identity.cert_fp, request_id)?;

    let mut guard = state.pending_joins.lock().expect("pending joins mutex");
    if let Some(entry) = guard.get_mut(request_id)
        && matches!(entry.state, PendingJoinState::Pending)
    {
        entry.state = PendingJoinState::Approved {
            server_ephemeral_pub: hex::encode(server_pub),
            salt: salt_hex,
            nonce,
            ciphertext,
        };
    }
    Ok(())
}

fn handle_fleet_join_status(
    state: &ServerState,
    request_id: &str,
    headers: &HeaderMap,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let device_id = headers
        .get("x-ferry-device-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let now = expiry::now().unwrap_or(0);

    let mut guard = state.pending_joins.lock().expect("pending joins mutex");
    let Some(entry) = guard.get_mut(request_id) else {
        return err_resp(StatusCode::NOT_FOUND, "Join request not found");
    };
    let authorized = (!token.is_empty() && ct_eq_hex(&entry.status_token, token))
        || (!entry.device_id.is_empty() && entry.device_id == device_id);
    if !authorized {
        return err_resp(StatusCode::FORBIDDEN, "Not authorized");
    }
    if matches!(entry.state, PendingJoinState::Pending) && entry.expires_at <= now {
        entry.state = PendingJoinState::Rejected;
    }
    let resp = match &entry.state {
        PendingJoinState::Pending => FleetJoinStatusResponse {
            status: "pending".into(),
            server_ephemeral_pub: None,
            salt: None,
            nonce: None,
            ciphertext: None,
        },
        PendingJoinState::Approved {
            server_ephemeral_pub,
            salt,
            nonce,
            ciphertext,
        } => FleetJoinStatusResponse {
            status: "approved".into(),
            server_ephemeral_pub: Some(server_ephemeral_pub.clone()),
            salt: Some(salt.clone()),
            nonce: Some(nonce.clone()),
            ciphertext: Some(ciphertext.clone()),
        },
        PendingJoinState::Rejected => FleetJoinStatusResponse {
            status: "rejected".into(),
            server_ephemeral_pub: None,
            salt: None,
            nonce: None,
            ciphertext: None,
        },
    };
    if !matches!(entry.state, PendingJoinState::Pending) {
        guard.remove(request_id);
    }
    json_resp(StatusCode::OK, &resp)
}

fn handle_fleet_join_cancel(
    state: &ServerState,
    request_id: &str,
    headers: &HeaderMap,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let device_id = headers
        .get("x-ferry-device-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let mut guard = state.pending_joins.lock().expect("pending joins mutex");
    if let Some(entry) = guard.get(request_id) {
        let authorized = (!token.is_empty() && ct_eq_hex(&entry.status_token, token))
            || (!entry.device_id.is_empty() && entry.device_id == device_id);
        if !authorized {
            return err_resp(StatusCode::FORBIDDEN, "Not authorized");
        }
        guard.remove(request_id);
    }
    json_resp(
        StatusCode::OK,
        &serde_json::json!({ "status": "cancelled" }),
    )
}

fn handle_offer(state: &ServerState, cfg: &Config, offer: OfferRequest) -> Response<Full<Bytes>> {
    match accept_offer_into_transfer(state, cfg, random_hex(16), offer) {
        Ok(resp) => json_resp(StatusCode::OK, &resp),
        Err(err) => err,
    }
}

async fn handle_upload_item(
    state: Arc<ServerState>,
    transfer_id: &str,
    index: usize,
    headers: &HeaderMap,
    mut body: Incoming,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");

    enum Prep {
        File {
            expected: u64,
            temp: NamedTempFile,
            progress: Arc<TransferProgressTrack>,
        },
        FolderFile {
            expected: u64,
            dest_path: PathBuf,
            progress: Arc<TransferProgressTrack>,
        },
    }

    let prep = {
        let transfers = state.transfers.lock().expect("transfers mutex");
        let Some(t) = transfers.get(transfer_id) else {
            return err_resp(StatusCode::NOT_FOUND, "Unknown or expired transfer");
        };
        if !ct_eq_hex(&t.upload_token, token) {
            return err_resp(StatusCode::FORBIDDEN, "Invalid upload token");
        }
        let progress = t.progress.clone();
        match &t.target {
            StagedTarget::Files { dest_dir, items } => {
                let Some(slot) = items.get(index) else {
                    return err_resp(StatusCode::BAD_REQUEST, "Item index out of range");
                };
                if slot.staged.is_some() {
                    return err_resp(StatusCode::CONFLICT, "Item already uploaded");
                }
                progress.begin_item(index, slot.requested.clone());
                match tempfile::Builder::new()
                    .prefix(".ferry-")
                    .tempfile_in(dest_dir)
                {
                    Ok(temp) => Prep::File {
                        expected: slot.expected_size,
                        temp,
                        progress,
                    },
                    Err(e) => {
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Staging file error: {e}"),
                        );
                    }
                }
            }
            StagedTarget::Folder {
                staging_dir, items, ..
            } => {
                let Some(slot) = items.get(index) else {
                    return err_resp(StatusCode::BAD_REQUEST, "Item index out of range");
                };
                if slot.staged_path.is_some() {
                    return err_resp(StatusCode::CONFLICT, "Item already uploaded");
                }
                let Ok(rel) = valid_rel_path(&slot.rel_path) else {
                    return err_resp(StatusCode::BAD_REQUEST, "Invalid relative path");
                };
                progress.begin_item(index, slot.rel_path.clone());
                let dest_path = staging_dir.path().join(rel);
                if let Some(parent) = dest_path.parent()
                    && let Err(e) = fs::create_dir_all(parent)
                {
                    return err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create staging subdir: {e}"),
                    );
                }
                Prep::FolderFile {
                    expected: slot.expected_size,
                    dest_path,
                    progress,
                }
            }
        }
    };

    match prep {
        Prep::File {
            expected,
            temp,
            progress,
        } => {
            let file_clone = match temp.as_file().try_clone() {
                Ok(f) => f,
                Err(e) => return err_resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")),
            };
            let mut writer = BufWriter::with_capacity(
                DISK_WRITE_BUFFER_BYTES,
                tokio::fs::File::from_std(file_clone),
            );
            let mut hasher = Sha256::new();
            let mut received = 0u64;
            while let Some(frame) = body.frame().await {
                let frame = match frame {
                    Ok(f) => f,
                    Err(e) => {
                        progress.abort_item();
                        return err_resp(StatusCode::BAD_REQUEST, format!("Stream error: {e}"));
                    }
                };
                if let Ok(data) = frame.into_data() {
                    let chunk_len = data.len() as u64;
                    received += chunk_len;
                    if received > expected {
                        progress.abort_item();
                        return err_resp(
                            StatusCode::BAD_REQUEST,
                            "Received more bytes than declared",
                        );
                    }
                    hasher.update(&data);
                    if let Err(e) = writer.write_all(&data).await {
                        progress.abort_item();
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Disk write error: {e}"),
                        );
                    }
                    progress.add_bytes(chunk_len);
                }
            }
            if received != expected {
                progress.abort_item();
                return err_resp(
                    StatusCode::BAD_REQUEST,
                    "Received fewer bytes than declared",
                );
            }
            if let Err(e) = writer.flush().await {
                progress.abort_item();
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Flush error: {e}"),
                );
            }
            if let Err(e) = writer.into_inner().sync_all().await {
                progress.abort_item();
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Sync error: {e}"),
                );
            }
            progress.finish_item(expected);
            let sha256 = hex::encode(hasher.finalize());
            let mut transfers = state.transfers.lock().expect("transfers mutex");
            let Some(t) = transfers.get_mut(transfer_id) else {
                return err_resp(StatusCode::NOT_FOUND, "Transfer cancelled during upload");
            };
            if let StagedTarget::Files { items, .. } = &mut t.target {
                items[index].staged = Some(temp);
                items[index].sha256 = Some(sha256.clone());
            }
            json_resp(
                StatusCode::OK,
                &ItemUploadResponse {
                    index,
                    size: expected,
                    sha256,
                },
            )
        }
        Prep::FolderFile {
            expected,
            dest_path,
            progress,
        } => {
            let std_file = match fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&dest_path)
            {
                Ok(f) => f,
                Err(e) => {
                    progress.abort_item();
                    return err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create staged file: {e}"),
                    );
                }
            };
            let mut writer = BufWriter::with_capacity(
                DISK_WRITE_BUFFER_BYTES,
                tokio::fs::File::from_std(std_file),
            );
            let mut hasher = Sha256::new();
            let mut received = 0u64;
            while let Some(frame) = body.frame().await {
                let frame = match frame {
                    Ok(f) => f,
                    Err(e) => {
                        progress.abort_item();
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(StatusCode::BAD_REQUEST, format!("Stream error: {e}"));
                    }
                };
                if let Ok(data) = frame.into_data() {
                    let chunk_len = data.len() as u64;
                    received += chunk_len;
                    if received > expected {
                        progress.abort_item();
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(
                            StatusCode::BAD_REQUEST,
                            "Received more bytes than declared",
                        );
                    }
                    hasher.update(&data);
                    if let Err(e) = writer.write_all(&data).await {
                        progress.abort_item();
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Disk write error: {e}"),
                        );
                    }
                    progress.add_bytes(chunk_len);
                }
            }
            if received != expected {
                progress.abort_item();
                let _ = fs::remove_file(&dest_path);
                return err_resp(
                    StatusCode::BAD_REQUEST,
                    "Received fewer bytes than declared",
                );
            }
            if let Err(e) = writer.flush().await {
                progress.abort_item();
                let _ = fs::remove_file(&dest_path);
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Flush error: {e}"),
                );
            }
            if let Err(e) = writer.into_inner().sync_all().await {
                progress.abort_item();
                let _ = fs::remove_file(&dest_path);
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Sync error: {e}"),
                );
            }
            progress.finish_item(expected);
            let sha256 = hex::encode(hasher.finalize());
            let mut transfers = state.transfers.lock().expect("transfers mutex");
            let Some(t) = transfers.get_mut(transfer_id) else {
                let _ = fs::remove_file(&dest_path);
                return err_resp(StatusCode::NOT_FOUND, "Transfer cancelled during upload");
            };
            if let StagedTarget::Folder { items, .. } = &mut t.target {
                items[index].staged_path = Some(dest_path);
                items[index].sha256 = Some(sha256.clone());
            }
            json_resp(
                StatusCode::OK,
                &ItemUploadResponse {
                    index,
                    size: expected,
                    sha256,
                },
            )
        }
    }
}

fn handle_commit(
    state: &ServerState,
    transfer_id: &str,
    headers: &HeaderMap,
    req: CommitRequest,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let transfer = {
        let mut transfers = state.transfers.lock().expect("transfers mutex");
        let Some(t) = transfers.get(transfer_id) else {
            return err_resp(StatusCode::NOT_FOUND, "Unknown or expired transfer");
        };
        if !ct_eq_hex(&t.upload_token, token) {
            return err_resp(StatusCode::FORBIDDEN, "Invalid upload token");
        }
        transfers.remove(transfer_id).expect("checked present")
    };

    let expires = match transfer.destination {
        Destination::Temporary(lt) => match expiry::now() {
            Ok(now) => Some(now + lt.seconds()),
            Err(e) => return err_resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}")),
        },
        Destination::Folder(_) => None,
    };

    let expected_hashes: HashMap<usize, &str> = req
        .items
        .iter()
        .map(|i| (i.index, i.sha256.as_str()))
        .collect();

    match transfer.target {
        StagedTarget::Files { dest_dir, items } => {
            if expected_hashes.len() != items.len() {
                return err_resp(StatusCode::BAD_REQUEST, "Commit item count mismatch");
            }
            for (idx, slot) in items.iter().enumerate() {
                let (Some(_), Some(actual)) = (&slot.staged, &slot.sha256) else {
                    return err_resp(StatusCode::BAD_REQUEST, format!("Item {idx} not uploaded"));
                };
                if expected_hashes.get(&idx).copied() != Some(actual.as_str()) {
                    return err_resp(
                        StatusCode::BAD_REQUEST,
                        format!("SHA-256 mismatch on item {idx}"),
                    );
                }
            }
            let mut saved = Vec::with_capacity(items.len());
            for slot in items {
                let staged = slot.staged.expect("verified above");
                let sha256 = slot.sha256.expect("verified above");
                match storage::commit_file_dedup(
                    staged,
                    &dest_dir,
                    &slot.requested,
                    slot.expected_size,
                    sha256,
                    expires,
                ) {
                    Ok(item) => saved.push(item),
                    Err(e) => {
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Commit failed: {e:#}"),
                        );
                    }
                }
            }
            let body = if saved.len() == 1 {
                format!(
                    "{} from {} → {}",
                    saved[0].saved_as,
                    transfer.sender_name,
                    transfer.destination.label()
                )
            } else {
                format!(
                    "{} files from {} → {}",
                    saved.len(),
                    transfer.sender_name,
                    transfer.destination.label()
                )
            };
            let now = expiry::now().unwrap_or(0);
            for item in &saved {
                state.record_received(RecentReceived {
                    id: random_hex(8),
                    timestamp: now,
                    sender_name: transfer.sender_name.clone(),
                    kind: OfferKind::Files,
                    title: item.saved_as.clone(),
                    path: Some(dest_dir.join(&item.saved_as).to_string_lossy().into_owned()),
                    size: item.size,
                    destination: transfer.destination.label().to_owned(),
                });
            }
            state.notify_desktop("Ferry · Received", &body);
            json_resp(
                StatusCode::OK,
                &CommitResponse {
                    status: "committed".into(),
                    saved,
                },
            )
        }
        StagedTarget::Folder {
            dest_dir,
            root_name,
            staging_dir,
            items,
        } => {
            if expected_hashes.len() != items.len() {
                return err_resp(StatusCode::BAD_REQUEST, "Commit item count mismatch");
            }
            let mut staged_items = Vec::with_capacity(items.len());
            for (idx, slot) in items.into_iter().enumerate() {
                let (Some(staged_path), Some(actual)) = (slot.staged_path, slot.sha256) else {
                    return err_resp(StatusCode::BAD_REQUEST, format!("Item {idx} not uploaded"));
                };
                if expected_hashes.get(&idx).copied() != Some(actual.as_str()) {
                    return err_resp(
                        StatusCode::BAD_REQUEST,
                        format!("SHA-256 mismatch on item {idx}"),
                    );
                }
                staged_items.push(StagedFolderItem {
                    rel_path: slot.rel_path,
                    staged_path,
                    size: slot.expected_size,
                    sha256: actual,
                });
            }
            let staged_root = staging_dir.keep();
            match storage::commit_folder_dedup(
                &staged_root,
                &dest_dir,
                &root_name,
                staged_items,
                expires,
            ) {
                Ok((final_root, saved)) => {
                    let total_size: u64 = saved.iter().map(|s| s.size).sum();
                    state.record_received(RecentReceived {
                        id: random_hex(8),
                        timestamp: expiry::now().unwrap_or(0),
                        sender_name: transfer.sender_name.clone(),
                        kind: OfferKind::Folder,
                        title: format!("{final_root}/ ({} files)", saved.len()),
                        path: Some(dest_dir.join(&final_root).to_string_lossy().into_owned()),
                        size: total_size,
                        destination: transfer.destination.label().to_owned(),
                    });
                    state.notify_desktop(
                        "Ferry · Folder received",
                        &format!(
                            "{final_root}/ ({} files) from {} → {}",
                            saved.len(),
                            transfer.sender_name,
                            transfer.destination.label()
                        ),
                    );
                    json_resp(
                        StatusCode::OK,
                        &CommitResponse {
                            status: "committed".into(),
                            saved,
                        },
                    )
                }
                Err(e) => {
                    let _ = fs::remove_dir_all(&staged_root);
                    err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Folder commit failed: {e:#}"),
                    )
                }
            }
        }
    }
}

fn handle_cancel(
    state: &ServerState,
    transfer_id: &str,
    headers: &HeaderMap,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let mut transfers = state.transfers.lock().expect("transfers mutex");
    let Some(t) = transfers.get(transfer_id) else {
        return err_resp(StatusCode::NOT_FOUND, "Transfer not found");
    };
    if !ct_eq_hex(&t.upload_token, token) {
        return err_resp(StatusCode::FORBIDDEN, "Invalid upload token");
    }
    transfers.remove(transfer_id);
    json_resp(
        StatusCode::OK,
        &serde_json::json!({ "status": "cancelled" }),
    )
}

fn handle_transfer_status(
    state: &ServerState,
    transfer_id: &str,
    headers: &HeaderMap,
) -> Response<Full<Bytes>> {
    let token = headers
        .get("x-ferry-upload-token")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let device_id = headers
        .get("x-ferry-device-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");

    let now = expiry::now().unwrap_or(0);
    {
        let mut pending = state.pending_offers.lock().expect("pending mutex");
        if let Some(entry) = pending.get_mut(transfer_id) {
            let authorized = (!token.is_empty() && ct_eq_hex(&entry.status_token, token))
                || (!entry.sender_device_id.is_empty() && entry.sender_device_id == device_id);
            if !authorized {
                return err_resp(
                    StatusCode::FORBIDDEN,
                    "Not authorized to poll this transfer",
                );
            }
            if matches!(entry.state, PendingState::Pending) && entry.expires_at <= now {
                entry.state = PendingState::Rejected;
            }
            let resp = match &entry.state {
                PendingState::Pending => TransferStatusResponse {
                    status: "pending".into(),
                    upload_token: None,
                    clipboard: None,
                    saved_as: None,
                    fleet_token: None,
                },
                PendingState::Accepted {
                    upload_token,
                    fleet_token,
                } => TransferStatusResponse {
                    status: "accepted".into(),
                    upload_token: Some(upload_token.clone()),
                    clipboard: None,
                    saved_as: None,
                    fleet_token: fleet_token.clone(),
                },
                PendingState::Completed {
                    clipboard,
                    saved_as,
                    fleet_token,
                } => TransferStatusResponse {
                    status: "completed".into(),
                    upload_token: None,
                    clipboard: Some(*clipboard),
                    saved_as: saved_as.clone(),
                    fleet_token: fleet_token.clone(),
                },
                PendingState::Rejected => TransferStatusResponse {
                    status: "rejected".into(),
                    upload_token: None,
                    clipboard: None,
                    saved_as: None,
                    fleet_token: None,
                },
            };
            if !matches!(entry.state, PendingState::Pending) {
                pending.remove(transfer_id);
            }
            return json_resp(StatusCode::OK, &resp);
        }
    }

    let transfers = state.transfers.lock().expect("transfers mutex");
    if transfers.contains_key(transfer_id) {
        json_resp(
            StatusCode::OK,
            &TransferStatusResponse {
                status: "accepted".into(),
                upload_token: None,
                clipboard: None,
                saved_as: None,
                fleet_token: None,
            },
        )
    } else {
        err_resp(StatusCode::NOT_FOUND, "Transfer not found")
    }
}

fn handle_join_start(state: &ServerState, req: JoinStartRequest) -> Response<Full<Bytes>> {
    let now = expiry::now().unwrap_or(0);
    let mut guard = state.invite.lock().expect("invite mutex");
    let Some(invite) = guard.as_mut() else {
        return err_resp(
            StatusCode::FORBIDDEN,
            "No active invite window. Run 'ferry invite' on this device first.",
        );
    };
    if invite.expires_at <= now || invite.failures >= MAX_JOIN_FAILURES {
        *guard = None;
        drop(guard);
        state.refresh_mdns();
        return err_resp(StatusCode::FORBIDDEN, "Invite window expired or locked");
    }
    // Validate client ephemeral key hex
    let Ok(c_pub) = hex::decode(&req.client_ephemeral_pub) else {
        return err_resp(StatusCode::BAD_REQUEST, "Invalid client ephemeral key");
    };
    if c_pub.len() != 32 {
        return err_resp(StatusCode::BAD_REQUEST, "Invalid client key length");
    }

    invite
        .sessions
        .retain(|_, s| s.created.elapsed() < Duration::from_secs(120));
    let (server_secret, server_pub) = new_ephemeral_x25519();
    let mut salt = [0u8; 16];
    let salt_hex = random_hex(16);
    if let Ok(sb) = hex::decode(&salt_hex) {
        salt.copy_from_slice(&sb);
    }
    let session_id = random_hex(16);
    let mut c_arr = [0u8; 32];
    c_arr.copy_from_slice(&c_pub);
    let shared = server_secret
        .diffie_hellman(&X25519Public::from(c_arr))
        .to_bytes();
    invite.sessions.insert(
        session_id.clone(),
        JoinSession {
            shared,
            salt,
            created: Instant::now(),
        },
    );
    json_resp(
        StatusCode::OK,
        &JoinStartResponse {
            session_id,
            server_ephemeral_pub: hex::encode(server_pub),
            salt: salt_hex,
        },
    )
}

fn handle_join_finish(
    state: &ServerState,
    cfg: &Config,
    req: JoinFinishRequest,
) -> Response<Full<Bytes>> {
    let now = expiry::now().unwrap_or(0);
    let Some(fk_hex) = cfg.fleet_key.as_deref() else {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "Fleet key unavailable");
    };
    let Ok(fleet_key) = FleetKey::from_hex(fk_hex) else {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "Fleet key invalid");
    };

    let mut guard = state.invite.lock().expect("invite mutex");
    let Some(invite) = guard.as_mut() else {
        return err_resp(StatusCode::FORBIDDEN, "No active invite window");
    };
    if invite.expires_at <= now || invite.failures >= MAX_JOIN_FAILURES {
        *guard = None;
        drop(guard);
        state.refresh_mdns();
        return err_resp(StatusCode::FORBIDDEN, "Invite window expired or locked");
    }
    let Some(session) = invite.sessions.remove(&req.session_id) else {
        return err_resp(StatusCode::BAD_REQUEST, "Unknown or expired join session");
    };
    let Ok((mac_key, aead_key)) = derive_join_keys(
        &session.shared,
        &invite.pin,
        &session.salt,
        &state.identity.cert_fp,
        &req.session_id,
    ) else {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "Key derivation failed");
    };
    let expected_client_mac = mac_join(&mac_key, "client");
    if !ct_eq_hex(&expected_client_mac, &req.client_mac) {
        invite.failures += 1;
        let locked = invite.failures >= MAX_JOIN_FAILURES;
        if locked {
            *guard = None;
            drop(guard);
            state.refresh_mdns();
            return err_resp(
                StatusCode::FORBIDDEN,
                "Wrong PIN — invite locked after too many attempts",
            );
        }
        return err_resp(StatusCode::FORBIDDEN, "Wrong PIN");
    }

    let Ok((nonce, ciphertext)) = encrypt_fleet_key(
        &aead_key,
        &fleet_key,
        &state.identity.cert_fp,
        &req.session_id,
    ) else {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "Encryption failed");
    };
    let server_mac = mac_join(&mac_key, "server");
    json_resp(
        StatusCode::OK,
        &JoinFinishResponse {
            nonce,
            ciphertext,
            server_mac,
            fleet_id: fleet_key.fleet_id(),
        },
    )
}
