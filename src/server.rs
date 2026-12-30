use crate::{
    crypto::{
        FleetKey, Identity, ct_eq_hex, derive_join_keys, encrypt_fleet_key, mac_join,
        new_ephemeral_x25519, random_hex, random_pin,
    },
    desktop,
    discovery::MdnsAdvertiser,
    expiry,
    model::{
        Config, Destination, MAX_FOLDER_ITEMS, MAX_JSON_BYTES, MAX_TEXT_BYTES, Policy,
        control_socket_path, lock_file, platform_name, valid_filename, valid_rel_path,
    },
    protocol::{
        CommitRequest, CommitResponse, ControlRequest, ControlResponse, ErrorResponse,
        InfoResponse, ItemUploadResponse, JoinFinishRequest, JoinFinishResponse, JoinStartRequest,
        JoinStartResponse, OfferKind, OfferRequest, OfferResponse, PROTOCOL_VERSION,
        TransferStatusResponse,
    },
    storage::{self, StagedFolderItem},
};
use anyhow::{Context, Result, ensure};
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
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tempfile::{NamedTempFile, TempDir};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, UnixListener},
    sync::oneshot,
};
use tokio_rustls::TlsAcceptor;
use x25519_dalek::PublicKey as X25519Public;

const MAX_AUTH_SKEW_SECS: u64 = 300;
const STAGING_TTL_SECS: u64 = 900;
const MAX_JOIN_FAILURES: u32 = 5;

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

struct ActiveTransfer {
    upload_token: String,
    sender_name: String,
    destination: Destination,
    created: Instant,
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

struct ServerState {
    identity: Identity,
    port: u16,
    transfers: Mutex<HashMap<String, ActiveTransfer>>,
    invite: Mutex<Option<ActiveInvite>>,
    mdns: Mutex<Option<MdnsAdvertiser>>,
}

impl ServerState {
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
                adv.update(&cfg.name, fleet_prefix.as_deref(), inv);
            }
        }
    }

    fn open_invite(&self, ttl_secs: u64) -> Result<(String, u64)> {
        let cfg = Config::read()?;
        ensure!(
            cfg.fleet_key.is_some(),
            "Not in a fleet yet. Run 'ferry init' first."
        );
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
        Ok((pin, expires_at))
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
        let _ = self.is_inviting();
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
        match MdnsAdvertiser::start(
            &identity.device_id,
            &cfg.name,
            local_addr.port(),
            fleet_prefix.as_deref(),
            false,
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
            Ok((pin, expires_at)) => ControlResponse::InviteOpened {
                pin,
                expires_at,
                port: state.port,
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

fn check_policy(cfg: &Config, trust: AuthTrust) -> std::result::Result<(), Response<Full<Bytes>>> {
    match (cfg.policy, trust) {
        (_, AuthTrust::Fleet) => Ok(()),
        (Policy::Open, AuthTrust::Unauthenticated) => Ok(()),
        (Policy::FleetOnly, AuthTrust::Unauthenticated) => Err(err_resp(
            StatusCode::FORBIDDEN,
            "Receiver accepts fleet devices only. Join the same fleet or change receiver policy.",
        )),
        (Policy::Ask, AuthTrust::Unauthenticated) => Err(err_resp(
            StatusCode::FORBIDDEN,
            "Interactive approval for non-fleet devices is not enabled on this receiver",
        )),
    }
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

    let trust = match verify_request_trust(&state, &cfg, &method, &path, &headers) {
        Ok(t) => t,
        Err(r) => return r,
    };
    if let Err(r) = check_policy(&cfg, trust) {
        return r;
    }

    if method == Method::POST && path == "/v2/offers" {
        let offer: OfferRequest = match read_json_body(req.into_body()).await {
            Ok(v) => v,
            Err(r) => return r,
        };
        return handle_offer(&state, &cfg, offer);
    }

    if let Some(rest) = path.strip_prefix("/v2/transfers/") {
        let parts: Vec<&str> = rest.split('/').collect();
        match (method, parts.as_slice()) {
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
            (Method::GET, [transfer_id, "status"]) => {
                return handle_transfer_status(&state, transfer_id);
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
    let info = InfoResponse {
        version: PROTOCOL_VERSION,
        device_id: state.identity.device_id.clone(),
        name: cfg.name.clone(),
        platform: platform_name().to_owned(),
        cert_fp: state.identity.cert_fp.clone(),
        fleet_id: fk.map(|k| k.fleet_id()),
        folders: cfg.folder_names(),
        temporary: true, // daemon itself runs the expiry loop
        policy: cfg.policy,
        inviting: state.is_inviting(),
        server_proof,
    };
    json_resp(StatusCode::OK, &info)
}

fn handle_offer(state: &ServerState, cfg: &Config, offer: OfferRequest) -> Response<Full<Bytes>> {
    let (dest_dir, lifetime) = match &offer.destination {
        Destination::Folder(label) => match cfg.destination_dir(label) {
            Ok(d) => (d, None),
            Err(e) => return err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")),
        },
        Destination::Temporary(lt) => match expiry::directory() {
            Ok(d) => (d, Some(*lt)),
            Err(e) => return err_resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}")),
        },
    };

    match offer.kind {
        OfferKind::Text => {
            let Some(text) = offer.text else {
                return err_resp(StatusCode::BAD_REQUEST, "Missing text payload");
            };
            if text.len() > MAX_TEXT_BYTES {
                return err_resp(StatusCode::PAYLOAD_TOO_LARGE, "Text exceeds 1 MiB limit");
            }
            let copied = desktop::write_clipboard(&text);
            let mut saved_as = None;
            if offer.save || !copied {
                let expires = lifetime.and_then(|lt| expiry::now().ok().map(|n| n + lt.seconds()));
                match storage::save_text_file(&dest_dir, &text, expires) {
                    Ok(saved) => saved_as = Some(saved.saved_as),
                    Err(e) => {
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Could not save text: {e:#}"),
                        );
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
            desktop::notify("Ferry · Text received", &note_body);
            json_resp(
                StatusCode::OK,
                &OfferResponse::Completed {
                    clipboard: copied,
                    saved_as,
                },
            )
        }
        OfferKind::Files => {
            if offer.items.is_empty() || offer.items.len() > MAX_FOLDER_ITEMS {
                return err_resp(StatusCode::BAD_REQUEST, "Invalid file count in offer");
            }
            let mut slots = Vec::with_capacity(offer.items.len());
            for item in &offer.items {
                if let Err(e) = valid_filename(&item.path) {
                    return err_resp(StatusCode::BAD_REQUEST, format!("{e:#}"));
                }
                slots.push(StagedFileSlot {
                    requested: item.path.clone(),
                    expected_size: item.size,
                    staged: None,
                    sha256: None,
                });
            }
            let transfer_id = random_hex(16);
            let upload_token = random_hex(16);
            let transfer = ActiveTransfer {
                upload_token: upload_token.clone(),
                sender_name: offer.sender_name,
                destination: offer.destination,
                created: Instant::now(),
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
            json_resp(
                StatusCode::OK,
                &OfferResponse::Accepted {
                    transfer_id,
                    upload_token,
                },
            )
        }
        OfferKind::Folder => {
            let Some(root_name) = offer.root_name else {
                return err_resp(StatusCode::BAD_REQUEST, "Missing root_name for folder");
            };
            if let Err(e) = valid_filename(&root_name) {
                return err_resp(StatusCode::BAD_REQUEST, format!("{e:#}"));
            }
            if offer.items.len() > MAX_FOLDER_ITEMS {
                return err_resp(StatusCode::BAD_REQUEST, "Folder has too many files");
            }
            let staging_dir = match tempfile::Builder::new()
                .prefix(".ferry-dir-")
                .tempdir_in(&dest_dir)
            {
                Ok(d) => d,
                Err(e) => {
                    return err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create folder staging dir: {e}"),
                    );
                }
            };
            for empty_rel in &offer.empty_dirs {
                let rel_pb = match valid_rel_path(empty_rel) {
                    Ok(p) => p,
                    Err(e) => return err_resp(StatusCode::BAD_REQUEST, format!("{e:#}")),
                };
                if let Err(e) = fs::create_dir_all(staging_dir.path().join(rel_pb)) {
                    return err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create subdirectory: {e}"),
                    );
                }
            }
            let mut slots = Vec::with_capacity(offer.items.len());
            for item in &offer.items {
                if let Err(e) = valid_rel_path(&item.path) {
                    return err_resp(StatusCode::BAD_REQUEST, format!("{e:#}"));
                }
                slots.push(StagedFolderSlot {
                    rel_path: item.path.clone(),
                    expected_size: item.size,
                    staged_path: None,
                    sha256: None,
                });
            }
            let transfer_id = random_hex(16);
            let upload_token = random_hex(16);
            let transfer = ActiveTransfer {
                upload_token: upload_token.clone(),
                sender_name: offer.sender_name,
                destination: offer.destination,
                created: Instant::now(),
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
            json_resp(
                StatusCode::OK,
                &OfferResponse::Accepted {
                    transfer_id,
                    upload_token,
                },
            )
        }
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
        File { expected: u64, temp: NamedTempFile },
        FolderFile { expected: u64, dest_path: PathBuf },
    }

    let prep = {
        let transfers = state.transfers.lock().expect("transfers mutex");
        let Some(t) = transfers.get(transfer_id) else {
            return err_resp(StatusCode::NOT_FOUND, "Unknown or expired transfer");
        };
        if !ct_eq_hex(&t.upload_token, token) {
            return err_resp(StatusCode::FORBIDDEN, "Invalid upload token");
        }
        match &t.target {
            StagedTarget::Files { dest_dir, items } => {
                let Some(slot) = items.get(index) else {
                    return err_resp(StatusCode::BAD_REQUEST, "Item index out of range");
                };
                if slot.staged.is_some() {
                    return err_resp(StatusCode::CONFLICT, "Item already uploaded");
                }
                match tempfile::Builder::new()
                    .prefix(".ferry-")
                    .tempfile_in(dest_dir)
                {
                    Ok(temp) => Prep::File {
                        expected: slot.expected_size,
                        temp,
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
                }
            }
        }
    };

    match prep {
        Prep::File { expected, temp } => {
            let file_clone = match temp.as_file().try_clone() {
                Ok(f) => f,
                Err(e) => return err_resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")),
            };
            let mut async_file = tokio::fs::File::from_std(file_clone);
            let mut hasher = Sha256::new();
            let mut received = 0u64;
            while let Some(frame) = body.frame().await {
                let frame = match frame {
                    Ok(f) => f,
                    Err(e) => {
                        return err_resp(StatusCode::BAD_REQUEST, format!("Stream error: {e}"));
                    }
                };
                if let Ok(data) = frame.into_data() {
                    received += data.len() as u64;
                    if received > expected {
                        return err_resp(
                            StatusCode::BAD_REQUEST,
                            "Received more bytes than declared",
                        );
                    }
                    hasher.update(&data);
                    if let Err(e) = async_file.write_all(&data).await {
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Disk write error: {e}"),
                        );
                    }
                }
            }
            if received != expected {
                return err_resp(
                    StatusCode::BAD_REQUEST,
                    "Received fewer bytes than declared",
                );
            }
            if let Err(e) = async_file.sync_all().await {
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Sync error: {e}"),
                );
            }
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
        } => {
            let std_file = match fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&dest_path)
            {
                Ok(f) => f,
                Err(e) => {
                    return err_resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("Could not create staged file: {e}"),
                    );
                }
            };
            let mut async_file = tokio::fs::File::from_std(std_file);
            let mut hasher = Sha256::new();
            let mut received = 0u64;
            while let Some(frame) = body.frame().await {
                let frame = match frame {
                    Ok(f) => f,
                    Err(e) => {
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(StatusCode::BAD_REQUEST, format!("Stream error: {e}"));
                    }
                };
                if let Ok(data) = frame.into_data() {
                    received += data.len() as u64;
                    if received > expected {
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(
                            StatusCode::BAD_REQUEST,
                            "Received more bytes than declared",
                        );
                    }
                    hasher.update(&data);
                    if let Err(e) = async_file.write_all(&data).await {
                        let _ = fs::remove_file(&dest_path);
                        return err_resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("Disk write error: {e}"),
                        );
                    }
                }
            }
            if received != expected {
                let _ = fs::remove_file(&dest_path);
                return err_resp(
                    StatusCode::BAD_REQUEST,
                    "Received fewer bytes than declared",
                );
            }
            if let Err(e) = async_file.sync_all().await {
                let _ = fs::remove_file(&dest_path);
                return err_resp(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Sync error: {e}"),
                );
            }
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
            desktop::notify("Ferry · Received", &body);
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
                    desktop::notify(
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

fn handle_transfer_status(state: &ServerState, transfer_id: &str) -> Response<Full<Bytes>> {
    let transfers = state.transfers.lock().expect("transfers mutex");
    if transfers.contains_key(transfer_id) {
        json_resp(
            StatusCode::OK,
            &TransferStatusResponse {
                status: "accepted".into(),
                upload_token: None,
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
