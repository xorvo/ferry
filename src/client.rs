use crate::{
    crypto::{
        FleetKey, Identity, client_tls_config, ct_eq_hex, decrypt_fleet_bundle, decrypt_fleet_key,
        derive_fleet_approve_key, derive_join_keys, mac_join, new_ephemeral_x25519, random_hex,
    },
    expiry,
    model::{
        Destination, MAX_FOLDER_ITEMS, MAX_JSON_BYTES, MAX_TEXT_BYTES, valid_filename,
        valid_rel_path,
    },
    protocol::{
        CommitItem, CommitRequest, CommitResponse, ErrorResponse, FleetBundle, FleetJoinRequest,
        FleetJoinRequestResponse, FleetJoinStatusResponse, FleetPeerInfo, FleetPeersResponse,
        FleetPeersSyncRequest, HubCommitResponse, HubOfferRequest, HubOfferResponse,
        HubPendingResponse, InfoResponse, ItemUploadResponse, JoinFinishRequest,
        JoinFinishResponse, JoinStartRequest, JoinStartResponse, OfferItem, OfferKind,
        OfferRequest, OfferResponse, PROTOCOL_VERSION, SavedItem, TransferStatusResponse,
    },
};
use anyhow::{Context, Result, anyhow, bail, ensure};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, combinators::BoxBody};
use hyper::{
    Method, Request, StatusCode,
    body::{Body, Frame, SizeHint},
    client::conn::http1::{self, SendRequest},
};
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, IsTerminal, Read, Write},
    net::SocketAddr,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context as TaskContext, Poll},
    time::{Duration, Instant},
};
use tokio::{net::TcpStream, sync::mpsc, time::timeout};
use tokio_rustls::TlsConnector;
use x25519_dalek::PublicKey as X25519Public;

struct ChannelBody {
    rx: mpsc::Receiver<std::result::Result<Bytes, io::Error>>,
    remaining: u64,
}

impl Body for ChannelBody {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<Option<std::result::Result<Frame<Self::Data>, Self::Error>>> {
        match self.rx.poll_recv(cx) {
            Poll::Ready(Some(Ok(chunk))) => {
                self.remaining = self.remaining.saturating_sub(chunk.len() as u64);
                Poll::Ready(Some(Ok(Frame::data(chunk))))
            }
            Poll::Ready(Some(Err(e))) => Poll::Ready(Some(Err(e))),
            Poll::Ready(None) => Poll::Ready(None),
            Poll::Pending => Poll::Pending,
        }
    }

    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.remaining)
    }
}

fn empty_body() -> BoxBody<Bytes, io::Error> {
    Full::new(Bytes::new())
        .map_err(|never| match never {})
        .boxed()
}

fn json_body<T: serde::Serialize>(val: &T) -> Result<BoxBody<Bytes, io::Error>> {
    let bytes = serde_json::to_vec(val)?;
    Ok(Full::new(Bytes::from(bytes))
        .map_err(|never| match never {})
        .boxed())
}

pub struct TextSendResult {
    pub clipboard: bool,
    pub saved_as: Option<String>,
    pub received_fleet_token: Option<String>,
}

pub struct PayloadSendResult {
    pub saved: Vec<SavedItem>,
    pub received_fleet_token: Option<String>,
}

pub struct ClientConn {
    sender: SendRequest<BoxBody<Bytes, io::Error>>,
    pub server_cert_fp: String,
    pub addr: SocketAddr,
    device_id: String,
    fleet_key: Option<FleetKey>,
}

impl ClientConn {
    pub async fn connect(
        addr: SocketAddr,
        device_id: String,
        fleet_key: Option<FleetKey>,
        connect_timeout: Duration,
    ) -> Result<Self> {
        let tcp = timeout(connect_timeout, TcpStream::connect(addr))
            .await
            .with_context(|| format!("Timed out connecting to {addr}"))?
            .with_context(|| format!("Could not connect to {addr}"))?;
        let _ = tcp.set_nodelay(true);

        let (tls_cfg, observed_fp) = client_tls_config();
        let connector = TlsConnector::from(tls_cfg);
        let server_name = ServerName::try_from("ferry.local").expect("valid DNS name");
        let tls = timeout(connect_timeout, connector.connect(server_name, tcp))
            .await
            .with_context(|| format!("TLS handshake timed out with {addr}"))?
            .with_context(|| format!("TLS handshake failed with {addr}"))?;

        let server_cert_fp = observed_fp
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .context("Missing server TLS certificate fingerprint")?;

        let (sender, conn) = http1::handshake(TokioIo::new(tls))
            .await
            .context("HTTP handshake failed")?;
        tokio::spawn(async move {
            let _ = conn.await;
        });

        Ok(Self {
            sender,
            server_cert_fp,
            addr,
            device_id,
            fleet_key,
        })
    }

    async fn send_request(
        &mut self,
        method: Method,
        uri: &str,
        body: BoxBody<Bytes, io::Error>,
        content_type: Option<&str>,
        upload_token: Option<&str>,
    ) -> Result<(StatusCode, Bytes)> {
        let path_only = uri.split('?').next().unwrap_or(uri);
        let mut builder = Request::builder()
            .method(method.clone())
            .uri(uri)
            .header("host", self.addr.to_string())
            .header("x-ferry-device-id", &self.device_id);

        if let Some(ct) = content_type {
            builder = builder.header("content-type", ct);
        }
        if let Some(tok) = upload_token {
            builder = builder.header("x-ferry-upload-token", tok);
        }
        if let Some(fk) = &self.fleet_key {
            let ts = expiry::now()?;
            let nonce = random_hex(16);
            let auth = fk.client_auth(
                &self.server_cert_fp,
                method.as_str(),
                path_only,
                &self.device_id,
                ts,
                &nonce,
            );
            builder = builder
                .header("x-ferry-timestamp", ts.to_string())
                .header("x-ferry-nonce", nonce)
                .header("x-ferry-auth", auth);
        }

        let req = builder.body(body)?;
        self.sender
            .ready()
            .await
            .context("Connection closed before request")?;
        let resp = self
            .sender
            .send_request(req)
            .await
            .context("HTTP request failed")?;
        let status = resp.status();
        let mut collected = Vec::new();
        let mut resp_body = resp.into_body();
        while let Some(frame) = resp_body.frame().await {
            let frame = frame.context("Read response body")?;
            if let Ok(data) = frame.into_data() {
                ensure!(
                    collected.len() + data.len() <= MAX_JSON_BYTES,
                    "Response body exceeded size limit"
                );
                collected.extend_from_slice(&data);
            }
        }
        Ok((status, Bytes::from(collected)))
    }

    fn parse_json_or_err<T: serde::de::DeserializeOwned>(
        status: StatusCode,
        body: &Bytes,
    ) -> Result<T> {
        if !status.is_success() {
            if let Ok(err) = serde_json::from_slice::<ErrorResponse>(body) {
                let clean: String = err.error.chars().filter(|c| !c.is_control()).collect();
                bail!("Receiver ({}): {clean}", status.as_u16());
            }
            bail!("Receiver returned HTTP {}", status.as_u16());
        }
        Ok(serde_json::from_slice(body)?)
    }

    pub async fn get_info(&mut self) -> Result<(InfoResponse, bool)> {
        let nonce = random_hex(16);
        let uri = format!("/v2/info?nonce={nonce}");
        let (status, body) = self
            .send_request(Method::GET, &uri, empty_body(), None, None)
            .await?;
        let info: InfoResponse = Self::parse_json_or_err(status, &body)?;
        ensure!(
            info.version == PROTOCOL_VERSION,
            "Incompatible Ferry protocol version {}",
            info.version
        );
        ensure!(
            info.cert_fp == self.server_cert_fp,
            "Certificate fingerprint mismatch"
        );
        let fleet_verified = match (&self.fleet_key, &info.server_proof) {
            (Some(fk), Some(proof)) => {
                fk.verify_server_proof(&self.server_cert_fp, &info.device_id, &nonce, proof)
            }
            _ => false,
        };
        Ok((info, fleet_verified))
    }

    async fn wait_for_approval(
        &mut self,
        transfer_id: &str,
        status_token: Option<&str>,
        poll_after_ms: u64,
        show_waiting: bool,
    ) -> Result<TransferStatusResponse> {
        let interval = Duration::from_millis(poll_after_ms.clamp(200, 2000));
        let deadline = Instant::now() + Duration::from_secs(125);
        let uri = format!("/v2/transfers/{transfer_id}/status");
        if show_waiting && io::stderr().is_terminal() {
            eprint!("Waiting for receiver to accept...");
            let _ = io::stderr().flush();
        }
        let result = loop {
            tokio::time::sleep(interval).await;
            let (status, body) = self
                .send_request(Method::GET, &uri, empty_body(), None, status_token)
                .await?;
            let resp: TransferStatusResponse = Self::parse_json_or_err(status, &body)?;
            match resp.status.as_str() {
                "pending" => {
                    if Instant::now() >= deadline {
                        break Err(anyhow!("Timed out waiting for receiver to accept"));
                    }
                }
                "accepted" | "completed" => break Ok(resp),
                "rejected" => break Err(anyhow!("Receiver declined the transfer")),
                other => break Err(anyhow!("Unexpected approval state: {other}")),
            }
        };
        if show_waiting && io::stderr().is_terminal() {
            eprint!("\r\x1b[2K");
            let _ = io::stderr().flush();
        }
        result
    }

    pub async fn send_text(
        &mut self,
        sender_name: &str,
        text: String,
        destination: Destination,
        save: bool,
    ) -> Result<TextSendResult> {
        ensure!(text.len() <= MAX_TEXT_BYTES, "Text exceeds the 1 MiB limit");
        let offer = OfferRequest {
            sender_name: sender_name.to_owned(),
            destination,
            kind: OfferKind::Text,
            root_name: None,
            empty_dirs: Vec::new(),
            items: Vec::new(),
            text: Some(text),
            save,
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/offers",
                json_body(&offer)?,
                Some("application/json"),
                None,
            )
            .await?;
        let resp: OfferResponse = Self::parse_json_or_err(status, &body)?;
        match resp {
            OfferResponse::Completed {
                clipboard,
                saved_as,
            } => Ok(TextSendResult {
                clipboard,
                saved_as,
                received_fleet_token: None,
            }),
            OfferResponse::Pending {
                transfer_id,
                poll_after_ms,
                status_token,
            } => {
                let approved = self
                    .wait_for_approval(&transfer_id, status_token.as_deref(), poll_after_ms, true)
                    .await?;
                Ok(TextSendResult {
                    clipboard: approved.clipboard.unwrap_or(false),
                    saved_as: approved.saved_as,
                    received_fleet_token: approved.fleet_token,
                })
            }
            OfferResponse::Accepted { .. } => bail!("Unexpected response for text transfer"),
        }
    }

    pub async fn send_payload(
        &mut self,
        sender_name: &str,
        payload: PreparedPayload,
        destination: Destination,
        show_progress: bool,
    ) -> Result<PayloadSendResult> {
        let total_bytes: u64 = payload.files.iter().map(|f| f.size).sum();
        let offer = OfferRequest {
            sender_name: sender_name.to_owned(),
            destination,
            kind: payload.kind,
            root_name: payload.root_name.clone(),
            empty_dirs: payload.empty_dirs.clone(),
            items: payload
                .files
                .iter()
                .map(|f| OfferItem {
                    path: f.rel_path.clone(),
                    size: f.size,
                })
                .collect(),
            text: None,
            save: false,
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/offers",
                json_body(&offer)?,
                Some("application/json"),
                None,
            )
            .await?;
        let resp: OfferResponse = Self::parse_json_or_err(status, &body)?;
        let (transfer_id, upload_token, received_fleet_token) = match resp {
            OfferResponse::Accepted {
                transfer_id,
                upload_token,
            } => (transfer_id, upload_token, None),
            OfferResponse::Pending {
                transfer_id,
                poll_after_ms,
                status_token,
            } => {
                let approved = self
                    .wait_for_approval(
                        &transfer_id,
                        status_token.as_deref(),
                        poll_after_ms,
                        show_progress,
                    )
                    .await?;
                let tok = approved
                    .upload_token
                    .context("Missing upload token after receiver approval")?;
                (transfer_id, tok, approved.fleet_token)
            }
            OfferResponse::Completed { .. } => {
                return Ok(PayloadSendResult {
                    saved: Vec::new(),
                    received_fleet_token: None,
                });
            }
        };

        let progress = Arc::new(AtomicU64::new(0));
        let started = Instant::now();
        let is_tty = show_progress && io::stderr().is_terminal();
        let mut committed_items = Vec::with_capacity(payload.files.len());

        let upload_res: Result<()> = async {
            for (index, item) in payload.files.into_iter().enumerate() {
                let sha256 = self
                    .upload_one_file(
                        "/v2/transfers",
                        &transfer_id,
                        &upload_token,
                        index,
                        item,
                        progress.clone(),
                        total_bytes,
                        started,
                        is_tty,
                    )
                    .await?;
                committed_items.push(CommitItem { index, sha256 });
            }
            Ok(())
        }
        .await;

        if is_tty {
            eprint!("\r\x1b[2K");
            let _ = io::stderr().flush();
        }

        if let Err(e) = upload_res {
            let cancel_uri = format!("/v2/transfers/{transfer_id}");
            let _ = self
                .send_request(
                    Method::DELETE,
                    &cancel_uri,
                    empty_body(),
                    None,
                    Some(&upload_token),
                )
                .await;
            return Err(e);
        }

        let commit_uri = format!("/v2/transfers/{transfer_id}/commit");
        let (status, body) = self
            .send_request(
                Method::POST,
                &commit_uri,
                json_body(&CommitRequest {
                    items: committed_items,
                })?,
                Some("application/json"),
                Some(&upload_token),
            )
            .await?;
        let commit_resp: CommitResponse = Self::parse_json_or_err(status, &body)?;
        Ok(PayloadSendResult {
            saved: commit_resp.saved,
            received_fleet_token,
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn upload_one_file(
        &mut self,
        uri_prefix: &str,
        transfer_id: &str,
        upload_token: &str,
        index: usize,
        item: PreparedFile,
        progress: Arc<AtomicU64>,
        total_bytes: u64,
        started: Instant,
        is_tty: bool,
    ) -> Result<String> {
        let (tx, rx) = mpsc::channel::<std::result::Result<Bytes, io::Error>>(8);
        let expected_size = item.size;
        let label = item.rel_path.clone();
        let prog_clone = progress.clone();

        let reader_handle = tokio::task::spawn_blocking(move || -> Result<String> {
            let mut file = item.file;
            let mut hasher = Sha256::new();
            let mut buf = vec![0u8; 64 * 1024];
            let mut remaining = expected_size;
            let mut last_draw = Instant::now() - Duration::from_secs(1);

            while remaining > 0 {
                let to_read = remaining.min(buf.len() as u64) as usize;
                let n = file.read(&mut buf[..to_read])?;
                if n == 0 {
                    let err = io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "Source file shrank while sending",
                    );
                    let _ = tx.blocking_send(Err(err));
                    bail!("Source file shrank while sending");
                }
                hasher.update(&buf[..n]);
                let chunk = Bytes::copy_from_slice(&buf[..n]);
                if tx.blocking_send(Ok(chunk)).is_err() {
                    bail!("Upload stream closed early by receiver");
                }
                remaining -= n as u64;
                let done = prog_clone.fetch_add(n as u64, Ordering::Relaxed) + n as u64;
                if is_tty && last_draw.elapsed() >= Duration::from_millis(80) {
                    draw_progress(&label, done, total_bytes, started.elapsed());
                    last_draw = Instant::now();
                }
            }
            if file.read(&mut buf[..1])? != 0 {
                let err = io::Error::other("Source file grew while sending");
                let _ = tx.blocking_send(Err(err));
                bail!("Source file grew while sending");
            }
            Ok(hex::encode(hasher.finalize()))
        });

        let body = ChannelBody {
            rx,
            remaining: expected_size,
        }
        .boxed();
        let uri = format!("{uri_prefix}/{transfer_id}/items/{index}");
        let (status, resp_body) = self
            .send_request(
                Method::PUT,
                &uri,
                body,
                Some("application/octet-stream"),
                Some(upload_token),
            )
            .await?;

        let local_hash = reader_handle
            .await
            .map_err(|_| anyhow!("File reader panicked"))??;
        let receipt: ItemUploadResponse = Self::parse_json_or_err(status, &resp_body)?;
        ensure!(
            receipt.index == index && receipt.size == expected_size && receipt.sha256 == local_hash,
            "SHA-256 verification failed for item {index}"
        );
        Ok(local_hash)
    }

    pub async fn join_via_pin(
        &mut self,
        identity: &Identity,
        my_name: &str,
        pin: &str,
    ) -> Result<FleetKey> {
        let (c_priv, c_pub) = new_ephemeral_x25519();
        let start_req = JoinStartRequest {
            device_id: identity.device_id.clone(),
            name: my_name.to_owned(),
            client_ephemeral_pub: hex::encode(c_pub),
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/join/start",
                json_body(&start_req)?,
                Some("application/json"),
                None,
            )
            .await?;
        let start_resp: JoinStartResponse = Self::parse_json_or_err(status, &body)?;

        let s_pub_bytes = hex::decode(&start_resp.server_ephemeral_pub)
            .context("Invalid server ephemeral key")?;
        ensure!(s_pub_bytes.len() == 32, "Invalid server key length");
        let mut s_pub_arr = [0u8; 32];
        s_pub_arr.copy_from_slice(&s_pub_bytes);
        let shared = c_priv
            .diffie_hellman(&X25519Public::from(s_pub_arr))
            .to_bytes();
        let salt = hex::decode(&start_resp.salt).context("Invalid salt")?;
        let (mac_key, aead_key) = derive_join_keys(
            &shared,
            pin,
            &salt,
            &self.server_cert_fp,
            &start_resp.session_id,
        )?;

        let finish_req = JoinFinishRequest {
            session_id: start_resp.session_id.clone(),
            client_mac: mac_join(&mac_key, "client"),
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/join/finish",
                json_body(&finish_req)?,
                Some("application/json"),
                None,
            )
            .await?;
        let finish_resp: JoinFinishResponse = Self::parse_json_or_err(status, &body)?;
        let expected_server_mac = mac_join(&mac_key, "server");
        ensure!(
            ct_eq_hex(&expected_server_mac, &finish_resp.server_mac),
            "Server PIN authentication failed"
        );
        let fleet_key = decrypt_fleet_key(
            &aead_key,
            &finish_resp.nonce,
            &finish_resp.ciphertext,
            &self.server_cert_fp,
            &start_resp.session_id,
        )?;
        ensure!(
            fleet_key.fleet_id() == finish_resp.fleet_id,
            "Decrypted fleet ID mismatch"
        );
        Ok(fleet_key)
    }

    pub async fn get_fleet_peers(&mut self) -> Result<FleetPeersResponse> {
        let (status, body) = self
            .send_request(Method::GET, "/v2/fleet/peers", empty_body(), None, None)
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn send_text_via_hub(
        &mut self,
        target_device_id: &str,
        target_name: &str,
        sender_name: &str,
        text: String,
        destination: Destination,
        save: bool,
    ) -> Result<HubOfferResponse> {
        let offer = HubOfferRequest {
            target_device_id: target_device_id.to_owned(),
            target_name: target_name.to_owned(),
            sender_name: sender_name.to_owned(),
            destination,
            kind: OfferKind::Text,
            root_name: None,
            empty_dirs: Vec::new(),
            items: Vec::new(),
            text: Some(text),
            save,
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/hub/offers",
                json_body(&offer)?,
                Some("application/json"),
                None,
            )
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn send_payload_via_hub(
        &mut self,
        target_device_id: &str,
        target_name: &str,
        sender_name: &str,
        payload: PreparedPayload,
        destination: Destination,
        show_progress: bool,
    ) -> Result<HubCommitResponse> {
        let total_bytes = payload.total_bytes;
        let offer = HubOfferRequest {
            target_device_id: target_device_id.to_owned(),
            target_name: target_name.to_owned(),
            sender_name: sender_name.to_owned(),
            destination,
            kind: payload.kind,
            root_name: payload.root_name.clone(),
            empty_dirs: payload.empty_dirs.clone(),
            items: payload
                .files
                .iter()
                .map(|f| OfferItem {
                    path: f.rel_path.clone(),
                    size: f.size,
                })
                .collect(),
            text: None,
            save: false,
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/hub/offers",
                json_body(&offer)?,
                Some("application/json"),
                None,
            )
            .await?;
        let resp: HubOfferResponse = Self::parse_json_or_err(status, &body)?;
        let (bundle_id, upload_token) = match resp {
            HubOfferResponse::Accepted {
                bundle_id,
                upload_token,
                ..
            } => (bundle_id, upload_token),
            HubOfferResponse::Queued {
                bundle_id,
                expires_at,
            } => {
                return Ok(HubCommitResponse {
                    status: "queued".to_owned(),
                    bundle_id,
                    expires_at,
                    saved: Vec::new(),
                });
            }
        };

        let progress = Arc::new(AtomicU64::new(0));
        let started = Instant::now();
        let is_tty = show_progress && io::stderr().is_terminal();
        let mut committed_items = Vec::with_capacity(payload.files.len());

        let upload_res: Result<()> = async {
            for (index, item) in payload.files.into_iter().enumerate() {
                let sha256 = self
                    .upload_one_file(
                        "/v2/hub/bundles",
                        &bundle_id,
                        &upload_token,
                        index,
                        item,
                        progress.clone(),
                        total_bytes,
                        started,
                        is_tty,
                    )
                    .await?;
                committed_items.push(CommitItem { index, sha256 });
            }
            Ok(())
        }
        .await;

        if is_tty {
            eprint!("\r\x1b[2K");
            let _ = io::stderr().flush();
        }

        if let Err(e) = upload_res {
            let cancel_uri = format!("/v2/hub/bundles/{bundle_id}");
            let _ = self
                .send_request(
                    Method::DELETE,
                    &cancel_uri,
                    empty_body(),
                    None,
                    Some(&upload_token),
                )
                .await;
            return Err(e);
        }

        let commit_uri = format!("/v2/hub/bundles/{bundle_id}/commit");
        let (status, body) = self
            .send_request(
                Method::POST,
                &commit_uri,
                json_body(&CommitRequest {
                    items: committed_items,
                })?,
                Some("application/json"),
                Some(&upload_token),
            )
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn get_hub_pending(&mut self) -> Result<HubPendingResponse> {
        let (status, body) = self
            .send_request(Method::GET, "/v2/hub/pending", empty_body(), None, None)
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn download_hub_item_to_file(
        &mut self,
        bundle_id: &str,
        index: usize,
        expected_sha256: &str,
        dest_path: &Path,
    ) -> Result<u64> {
        let uri = format!("/v2/hub/bundles/{bundle_id}/items/{index}");
        let mut builder = Request::builder()
            .method(Method::GET)
            .uri(&uri)
            .header("host", self.addr.to_string())
            .header("x-ferry-device-id", &self.device_id);
        if let Some(fk) = &self.fleet_key {
            let ts = expiry::now()?;
            let nonce = random_hex(16);
            let auth = fk.client_auth(
                &self.server_cert_fp,
                "GET",
                &uri,
                &self.device_id,
                ts,
                &nonce,
            );
            builder = builder
                .header("x-ferry-timestamp", ts.to_string())
                .header("x-ferry-nonce", nonce)
                .header("x-ferry-auth", auth);
        }
        let req = builder.body(empty_body())?;
        self.sender
            .ready()
            .await
            .context("Connection closed before hub download")?;
        let resp = self
            .sender
            .send_request(req)
            .await
            .context("Hub item download request failed")?;
        if !resp.status().is_success() {
            let status = resp.status();
            let mut err_buf = Vec::new();
            let mut b = resp.into_body();
            while let Some(frame) = b.frame().await {
                if let Ok(f) = frame
                    && let Ok(d) = f.into_data()
                    && err_buf.len() < 4096
                {
                    err_buf.extend_from_slice(&d);
                }
            }
            let msg = serde_json::from_slice::<ErrorResponse>(&err_buf)
                .map(|e| e.error)
                .unwrap_or_else(|_| format!("HTTP {status}"));
            bail!("{msg}");
        }

        let mut file = tokio::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(dest_path)
            .await?;
        let mut hasher = Sha256::new();
        let mut total = 0u64;
        let mut resp_body = resp.into_body();
        while let Some(frame) = resp_body.frame().await {
            let frame = frame.context("Hub download stream interrupted")?;
            if let Ok(chunk) = frame.into_data() {
                hasher.update(&chunk);
                tokio::io::AsyncWriteExt::write_all(&mut file, &chunk).await?;
                total = total.saturating_add(chunk.len() as u64);
            }
        }
        tokio::io::AsyncWriteExt::flush(&mut file).await?;
        let actual_sha = hex::encode(hasher.finalize());
        if !ct_eq_hex(&actual_sha, expected_sha256) {
            let _ = tokio::fs::remove_file(dest_path).await;
            bail!("SHA-256 mismatch downloading hub item {index}");
        }
        Ok(total)
    }

    pub async fn ack_hub_bundle(&mut self, bundle_id: &str) -> Result<()> {
        let uri = format!("/v2/hub/bundles/{bundle_id}/ack");
        let (status, body) = self
            .send_request(Method::POST, &uri, empty_body(), None, None)
            .await?;
        let _: serde_json::Value = Self::parse_json_or_err(status, &body)?;
        Ok(())
    }

    pub async fn sync_fleet_peers(
        &mut self,
        peers: Vec<FleetPeerInfo>,
    ) -> Result<FleetPeersResponse> {
        let req = FleetPeersSyncRequest { peers };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/fleet/peers",
                json_body(&req)?,
                Some("application/json"),
                None,
            )
            .await?;
        if status == StatusCode::NOT_FOUND || status == StatusCode::METHOD_NOT_ALLOWED {
            return self.get_fleet_peers().await;
        }
        Self::parse_json_or_err(status, &body)
    }

    pub async fn submit_fleet_join_request(
        &mut self,
        request_id: &str,
        my_name: &str,
        my_platform: &str,
        client_pub_hex: &str,
    ) -> Result<FleetJoinRequestResponse> {
        let req = FleetJoinRequest {
            request_id: request_id.to_owned(),
            device_id: self.device_id.clone(),
            name: my_name.to_owned(),
            platform: my_platform.to_owned(),
            client_ephemeral_pub: client_pub_hex.to_owned(),
        };
        let (status, body) = self
            .send_request(
                Method::POST,
                "/v2/fleet/join-request",
                json_body(&req)?,
                Some("application/json"),
                None,
            )
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn poll_fleet_join_status(
        &mut self,
        request_id: &str,
        status_token: &str,
    ) -> Result<FleetJoinStatusResponse> {
        let path = format!("/v2/fleet/join-request/{request_id}/status");
        let (status, body) = self
            .send_request(Method::GET, &path, empty_body(), None, Some(status_token))
            .await?;
        Self::parse_json_or_err(status, &body)
    }

    pub async fn cancel_fleet_join(&mut self, request_id: &str, status_token: &str) {
        let path = format!("/v2/fleet/join-request/{request_id}");
        let _ = self
            .send_request(
                Method::DELETE,
                &path,
                empty_body(),
                None,
                Some(status_token),
            )
            .await;
    }

    pub fn decrypt_approved_fleet_bundle(
        &self,
        request_id: &str,
        client_secret: &x25519_dalek::StaticSecret,
        resp: &FleetJoinStatusResponse,
    ) -> Result<FleetBundle> {
        let server_pub_hex = resp
            .server_ephemeral_pub
            .as_deref()
            .context("Missing server ephemeral key")?;
        let salt_hex = resp.salt.as_deref().context("Missing salt")?;
        let nonce_hex = resp.nonce.as_deref().context("Missing nonce")?;
        let ct_hex = resp.ciphertext.as_deref().context("Missing ciphertext")?;

        let s_pub = hex::decode(server_pub_hex)?;
        ensure!(s_pub.len() == 32, "Invalid server key length");
        let mut s_arr = [0u8; 32];
        s_arr.copy_from_slice(&s_pub);
        let salt = hex::decode(salt_hex)?;
        let shared = client_secret
            .diffie_hellman(&X25519Public::from(s_arr))
            .to_bytes();
        let aead_key = derive_fleet_approve_key(&shared, &salt, &self.server_cert_fp, request_id)?;
        let pt = decrypt_fleet_bundle(
            &aead_key,
            nonce_hex,
            ct_hex,
            &self.server_cert_fp,
            request_id,
        )?;
        Ok(serde_json::from_slice(&pt)?)
    }
}

fn draw_progress(label: &str, done: u64, total: u64, elapsed: Duration) {
    let pct = if total > 0 {
        (done as f64 / total as f64 * 100.0).min(100.0)
    } else {
        100.0
    };
    let secs = elapsed.as_secs_f64().max(0.001);
    let mbps = (done as f64 / 1_048_576.0) / secs;
    let short: String = label.chars().take(28).collect();
    eprint!(
        "\r\x1b[2K  {short:<28} {:5.1}%  {} / {}  {mbps:.1} MiB/s",
        pct,
        human_bytes(done),
        human_bytes(total)
    );
    let _ = io::stderr().flush();
}

pub fn human_bytes(n: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let f = n as f64;
    if f >= GIB {
        format!("{:.2} GiB", f / GIB)
    } else if f >= MIB {
        format!("{:.1} MiB", f / MIB)
    } else if f >= KIB {
        format!("{:.1} KiB", f / KIB)
    } else {
        format!("{n} B")
    }
}

pub struct PreparedFile {
    pub rel_path: String,
    pub size: u64,
    pub file: File,
}

pub struct PreparedPayload {
    pub kind: OfferKind,
    pub root_name: Option<String>,
    pub empty_dirs: Vec<String>,
    pub files: Vec<PreparedFile>,
    pub summary_label: String,
    pub total_bytes: u64,
}

fn open_regular_file(path: &Path) -> Result<(File, u64)> {
    let meta = path
        .symlink_metadata()
        .with_context(|| format!("Cannot inspect {}", path.display()))?;
    ensure!(
        meta.is_file(),
        "Only regular files (not symlinks/devices) can be sent: {}",
        path.display()
    );
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("Cannot open {}", path.display()))?;
    let fmeta = file.metadata()?;
    ensure!(fmeta.is_file(), "Not a regular file: {}", path.display());
    Ok((file, fmeta.len()))
}

pub fn prepare_paths(paths: &[PathBuf]) -> Result<PreparedPayload> {
    ensure!(!paths.is_empty(), "No paths provided");
    if paths.len() == 1 {
        let meta = paths[0]
            .symlink_metadata()
            .with_context(|| format!("Cannot inspect {}", paths[0].display()))?;
        if meta.is_dir() {
            return prepare_folder(&paths[0]);
        }
    }

    let mut files = Vec::with_capacity(paths.len());
    let mut seen = std::collections::HashSet::new();
    let mut total_bytes = 0u64;
    for p in paths {
        let meta = p
            .symlink_metadata()
            .with_context(|| format!("Cannot inspect {}", p.display()))?;
        ensure!(
            !meta.is_dir(),
            "Send one folder at a time, or select regular files (got directory {})",
            p.display()
        );
        let name = p
            .file_name()
            .and_then(|s| s.to_str())
            .context("Expected a UTF-8 file name")?
            .to_owned();
        valid_filename(&name)?;
        ensure!(
            seen.insert(name.clone()),
            "Duplicate file name in batch: {name}"
        );
        let (file, size) = open_regular_file(p)?;
        total_bytes = total_bytes.saturating_add(size);
        files.push(PreparedFile {
            rel_path: name,
            size,
            file,
        });
    }
    let summary_label = if files.len() == 1 {
        format!("{} ({})", files[0].rel_path, human_bytes(total_bytes))
    } else {
        format!(
            "{} + {} more ({})",
            files[0].rel_path,
            files.len() - 1,
            human_bytes(total_bytes)
        )
    };
    Ok(PreparedPayload {
        kind: OfferKind::Files,
        root_name: None,
        empty_dirs: Vec::new(),
        files,
        summary_label,
        total_bytes,
    })
}

fn prepare_folder(dir: &Path) -> Result<PreparedPayload> {
    let canon = dir.canonicalize()?;
    let root_name = canon
        .file_name()
        .and_then(|s| s.to_str())
        .context("Folder must have a visible UTF-8 name")?
        .to_owned();
    valid_filename(&root_name)?;

    let mut files = Vec::new();
    let mut empty_dirs = Vec::new();
    let mut total_bytes = 0u64;

    fn walk(
        base: &Path,
        current: &Path,
        files: &mut Vec<PreparedFile>,
        empty_dirs: &mut Vec<String>,
        total_bytes: &mut u64,
    ) -> Result<()> {
        let mut entries: Vec<_> = fs::read_dir(current)?.collect::<std::result::Result<_, _>>()?;
        entries.sort_by_key(|e| e.file_name());
        let mut has_any = false;
        for entry in entries {
            let path = entry.path();
            let meta = path.symlink_metadata()?;
            if meta.is_symlink() {
                continue; // skip symlinks inside folders safely
            }
            let rel = path
                .strip_prefix(base)?
                .to_str()
                .context("Folder contains non-UTF-8 path")?
                .replace('\\', "/");
            valid_rel_path(&rel)?;
            if meta.is_dir() {
                has_any = true;
                walk(base, &path, files, empty_dirs, total_bytes)?;
            } else if meta.is_file() {
                ensure!(
                    files.len() < MAX_FOLDER_ITEMS,
                    "Folder exceeds {MAX_FOLDER_ITEMS} file limit"
                );
                has_any = true;
                let (file, size) = open_regular_file(&path)?;
                *total_bytes = total_bytes.saturating_add(size);
                files.push(PreparedFile {
                    rel_path: rel,
                    size,
                    file,
                });
            }
        }
        if !has_any && current != base {
            let rel = current
                .strip_prefix(base)?
                .to_str()
                .context("Folder contains non-UTF-8 path")?
                .replace('\\', "/");
            valid_rel_path(&rel)?;
            empty_dirs.push(rel);
        }
        Ok(())
    }

    walk(
        &canon,
        &canon,
        &mut files,
        &mut empty_dirs,
        &mut total_bytes,
    )?;
    let summary_label = format!(
        "{root_name}/ ({} files, {})",
        files.len(),
        human_bytes(total_bytes)
    );
    Ok(PreparedPayload {
        kind: OfferKind::Folder,
        root_name: Some(root_name),
        empty_dirs,
        files,
        summary_label,
        total_bytes,
    })
}
