use serde_json::Value;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Output},
    thread,
    time::Duration,
};
use tempfile::TempDir;

const BIN: &str = env!("CARGO_BIN_EXE_ferry");

struct DaemonGuard(Child);
impl Drop for DaemonGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct Node {
    _tmp: TempDir,
    home: PathBuf,
}

impl Node {
    fn new(name: &str) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().canonicalize().unwrap();
        let n = Self { _tmp: tmp, home };
        n.ok(&["rename", name]);
        n
    }

    fn cmd(&self) -> Command {
        let mut c = Command::new(BIN);
        c.env("HOME", &self.home)
            .env("SSH_CONNECTION", "1 2 3 4") // disable macOS GUI clipboard/notify side effects in tests
            .env_remove("XDG_CONFIG_HOME")
            .env_remove("XDG_DATA_HOME")
            .env_remove("XDG_STATE_HOME")
            .env_remove("XDG_RUNTIME_DIR")
            .env_remove("DISPLAY")
            .env_remove("WAYLAND_DISPLAY")
            .current_dir(&self.home);
        c
    }

    fn run(&self, args: &[&str], expect_ok: bool) -> Output {
        let out = self.cmd().args(args).output().unwrap();
        assert_eq!(
            out.status.success(),
            expect_ok,
            "args={args:?}\nstdout={}\nstderr={}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        out
    }

    fn ok(&self, args: &[&str]) -> Output {
        self.run(args, true)
    }

    fn fail(&self, args: &[&str]) -> Output {
        self.run(args, false)
    }

    fn start_daemon(&self, port: u16) -> (DaemonGuard, String) {
        let child = self
            .cmd()
            .args([
                "daemon",
                "--bind",
                "127.0.0.1",
                "--port",
                &port.to_string(),
                "--no-mdns",
            ])
            .spawn()
            .unwrap();
        let guard = DaemonGuard(child);
        for _ in 0..100 {
            let out = self.ok(&["status"]);
            let stdout = String::from_utf8_lossy(&out.stdout);
            if stdout.contains("Daemon · running")
                && std::net::TcpStream::connect(("127.0.0.1", port)).is_ok()
            {
                return (guard, format!("127.0.0.1:{port}"));
            }
            thread::sleep(Duration::from_millis(30));
        }
        panic!("daemon never started on port {port}");
    }
}

fn free_port() -> u16 {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    l.local_addr().unwrap().port()
}

fn extract_token(init_stdout: &str) -> String {
    init_stdout
        .lines()
        .find_map(|line| {
            let start = line.find("ferry://join?v=2&k=")?;
            let rest = &line[start..];
            Some(rest.trim_end_matches('\'').trim().to_owned())
        })
        .expect("token in init output")
}

#[test]
fn fleet_files_auto_suffix_unicode_and_named_folders() {
    let sender = Node::new("mac-test");
    let receiver = Node::new("server-test");

    let init = sender.ok(&["init"]);
    let token = extract_token(&String::from_utf8_lossy(&init.stdout));
    receiver.ok(&["join", &token]);

    let work = receiver.home.join("Work Files");
    fs::create_dir(&work).unwrap();
    receiver.ok(&["allow", "Work", "Work Files"]);

    let port = free_port();
    let (_d, addr) = receiver.start_daemon(port);

    let file = "京都 '$(touch pwn).bin";
    let bytes: Vec<u8> = (0..=255u8).cycle().take(512 * 1024 + 17).collect();
    fs::write(sender.home.join(file), &bytes).unwrap();
    fs::write(sender.home.join("zero.txt"), []).unwrap();

    // Dry run does not create Inbox
    sender.ok(&["send", file, "--to", &addr, "--dry-run"]);
    let inbox = receiver.home.join("Ferry/Inbox");
    assert!(!inbox.exists());

    // Multi-file transfer
    sender.ok(&["send", file, "zero.txt", "--to", &addr]);
    assert_eq!(fs::read(inbox.join(file)).unwrap(), bytes);
    assert_eq!(
        fs::metadata(inbox.join(file)).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(fs::metadata(inbox.join("zero.txt")).unwrap().len(), 0);
    assert!(!receiver.home.join("pwn").exists());

    // Duplicate send auto-suffixes instead of overwriting
    fs::write(sender.home.join("zero.txt"), b"second copy").unwrap();
    sender.ok(&["send", "zero.txt", "--to", &addr]);
    assert_eq!(fs::read(inbox.join("zero.txt")).unwrap(), b"");
    assert_eq!(
        fs::read(inbox.join("zero (2).txt")).unwrap(),
        b"second copy"
    );

    // Named folder send + disallow enforcement
    sender.ok(&["send", "zero.txt", "--to", &addr, "--folder", "Work"]);
    assert_eq!(fs::read(work.join("zero.txt")).unwrap(), b"second copy");
    receiver.ok(&["disallow", "Work"]);
    sender.fail(&["send", "zero.txt", "--to", &addr, "--folder", "Work"]);
}

#[test]
fn folder_transfer_auto_suffix_and_temp_expiry() {
    let sender = Node::new("sender");
    let receiver = Node::new("receiver");

    let init = sender.ok(&["init"]);
    let token = extract_token(&String::from_utf8_lossy(&init.stdout));
    receiver.ok(&["join", &token]);

    let port = free_port();
    let (_d, addr) = receiver.start_daemon(port);

    let trip = sender.home.join("Trip");
    fs::create_dir_all(trip.join("day1")).unwrap();
    fs::create_dir_all(trip.join("empty_sub")).unwrap();
    fs::write(trip.join("notes.txt"), "hello trip").unwrap();
    fs::write(trip.join("day1/photo.jpg"), b"jpegbytes").unwrap();

    // Send folder twice -> Trip/ and Trip (2)/
    sender.ok(&["send", "Trip", "--to", &addr]);
    sender.ok(&["send", "Trip", "--to", &addr]);
    let inbox = receiver.home.join("Ferry/Inbox");
    assert_eq!(
        fs::read_to_string(inbox.join("Trip/notes.txt")).unwrap(),
        "hello trip"
    );
    assert_eq!(
        fs::read(inbox.join("Trip/day1/photo.jpg")).unwrap(),
        b"jpegbytes"
    );
    assert!(inbox.join("Trip/empty_sub").is_dir());
    assert!(inbox.join("Trip (2)/day1/photo.jpg").is_file());

    // Send temporary folder & expire via leases
    sender.ok(&["send", "Trip", "--to", &addr, "--temp", "15m"]);
    let temp = receiver.home.join("Ferry/Temporary");
    assert!(temp.join("Trip/notes.txt").is_file());
    assert!(temp.join("Trip/day1/photo.jpg").is_file());

    // Modify one file so expiry must keep it, while deleting the unchanged file
    fs::write(temp.join("Trip/notes.txt"), "edited by user").unwrap();
    let leases = receiver.home.join(".config/ferry/leases");
    for entry in fs::read_dir(&leases).unwrap() {
        let p = entry.unwrap().path();
        if p.extension().is_some_and(|e| e == "json") {
            let mut v: Value = serde_json::from_slice(&fs::read(&p).unwrap()).unwrap();
            v["expires"] = serde_json::json!(0);
            fs::write(&p, serde_json::to_vec(&v).unwrap()).unwrap();
        }
    }
    receiver.ok(&["clean"]);
    assert!(!temp.join("Trip/day1/photo.jpg").exists());
    assert!(!temp.join("Trip/day1").exists()); // empty parent pruned!
    assert_eq!(
        fs::read_to_string(temp.join("Trip/notes.txt")).unwrap(),
        "edited by user"
    );
}

#[test]
fn text_transfer_policy_and_device_blocking() {
    let stranger = Node::new("stranger");
    let receiver = Node::new("receiver");
    receiver.ok(&["init"]);

    let port = free_port();
    let (_d, addr) = receiver.start_daemon(port);

    // Stranger rejected under default fleet-only policy
    stranger.fail(&["send", "--text", "hi there", "--to", &addr]);

    // Open policy accepts non-fleet text (saved to Inbox since headless)
    receiver.ok(&["policy", "open"]);
    let out = stranger.ok(&["send", "--text", "https://example.com", "--to", &addr]);
    assert!(String::from_utf8_lossy(&out.stdout).contains("saved as Note-"));
    let inbox = receiver.home.join("Ferry/Inbox");
    let saved: Vec<_> = fs::read_dir(&inbox).unwrap().collect();
    assert_eq!(saved.len(), 1);
    let note_path = saved[0].as_ref().unwrap().path();
    assert_eq!(
        fs::read_to_string(note_path).unwrap(),
        "https://example.com"
    );

    // Block stranger's device_id -> refused even in open policy
    let id_json: Value = serde_json::from_slice(
        &fs::read(stranger.home.join(".config/ferry/identity.json")).unwrap(),
    )
    .unwrap();
    let stranger_id = id_json["device_id"].as_str().unwrap();
    receiver.ok(&["block", stranger_id]);
    stranger.fail(&["send", "--text", "blocked", "--to", &addr]);
    receiver.ok(&["unblock", stranger_id]);
    stranger.ok(&["send", "--text", "allowed again", "--to", &addr]);
}

#[test]
fn pin_join_transfers_fleet_key_over_tls() {
    let inviter = Node::new("inviter");
    let joiner = Node::new("joiner");

    inviter.ok(&["init"]);
    let port = free_port();
    let (_d, addr) = inviter.start_daemon(port);

    // Open invite via control socket directly using ferry library helper? We can run
    // `ferry invite` in a child process and parse its printed PIN!
    let mut inv_child = inviter
        .cmd()
        .args(["invite", "--minutes", "2"])
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let stdout = inv_child.stdout.take().unwrap();
    let pin = read_pin_from_stdout(stdout);

    // Wrong PIN fails
    joiner.fail(&["join", "--from", &addr, "--pin", "000000"]);

    // Correct PIN succeeds and lets joiner send under fleet-only policy!
    joiner.ok(&["join", "--from", &addr, "--pin", &pin]);
    let _ = inv_child.kill();
    let _ = inv_child.wait();

    fs::write(joiner.home.join("welcome.txt"), "joined via pin").unwrap();
    joiner.ok(&["send", "welcome.txt", "--to", &addr]);
    assert_eq!(
        fs::read_to_string(inviter.home.join("Ferry/Inbox/welcome.txt")).unwrap(),
        "joined via pin"
    );
}

#[test]
fn ask_mode_accept_decline_and_auto_trust() {
    let sender = Node::new("iphone-sim");
    let receiver = Node::new("mac-mini-sim");
    // Receiver has NO fleet key initially and uses ask policy
    receiver.ok(&["policy", "ask"]);

    let port = free_port();
    let (_d, addr) = receiver.start_daemon(port);

    // 1. Decline a pending text offer
    let decline_sender = sender
        .cmd()
        .args(["send", "--text", "please decline me", "--to", &addr])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let tid = wait_for_pending_id(&receiver);
    receiver.ok(&["decline", &tid]);
    let decline_out = decline_sender.wait_with_output().unwrap();
    assert!(!decline_out.status.success());
    assert!(
        String::from_utf8_lossy(&decline_out.stderr).contains("declined"),
        "stderr={}",
        String::from_utf8_lossy(&decline_out.stderr)
    );

    // 2. Accept once for a file transfer (does not trust sender yet)
    fs::write(sender.home.join("once.txt"), "one time").unwrap();
    let once_sender = sender
        .cmd()
        .args(["send", "once.txt", "--to", &addr])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let tid2 = wait_for_pending_id(&receiver);
    receiver.ok(&["accept", &tid2]);
    let once_out = once_sender.wait_with_output().unwrap();
    assert!(
        once_out.status.success(),
        "stderr={}",
        String::from_utf8_lossy(&once_out.stderr)
    );
    assert_eq!(
        fs::read_to_string(receiver.home.join("Ferry/Inbox/once.txt")).unwrap(),
        "one time"
    );

    // 3. Accept & Trust pairs both devices automatically (auto-generating a fleet key!)
    fs::write(sender.home.join("trust.txt"), "trust me").unwrap();
    let trust_sender = sender
        .cmd()
        .args(["send", "trust.txt", "--to", &addr])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let tid3 = wait_for_pending_id(&receiver);
    receiver.ok(&["accept", &tid3, "--trust"]);
    let trust_out = trust_sender.wait_with_output().unwrap();
    assert!(
        trust_out.status.success(),
        "stderr={}",
        String::from_utf8_lossy(&trust_out.stderr)
    );
    assert_eq!(
        fs::read_to_string(receiver.home.join("Ferry/Inbox/trust.txt")).unwrap(),
        "trust me"
    );

    // 4. Subsequent transfer auto-accepts immediately even under fleet-only!
    receiver.ok(&["policy", "fleet-only"]);
    fs::write(sender.home.join("auto.txt"), "zero prompt").unwrap();
    sender.ok(&["send", "auto.txt", "--to", &addr]);
    assert_eq!(
        fs::read_to_string(receiver.home.join("Ferry/Inbox/auto.txt")).unwrap(),
        "zero prompt"
    );
}

#[test]
fn fleet_visibility_approver_and_request_to_join() {
    let approver = Node::new("approver");
    approver.ok(&["fleet", "create", "Horvo Home"]);
    approver.ok(&["fleet", "approver", "on"]);
    let (_d, addr_str) = approver.start_daemon(free_port());
    let addr: std::net::SocketAddr = addr_str.parse().unwrap();

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let requester_id = ferry::crypto::random_hex(16);
        let mut conn = ferry::client::ClientConn::connect(
            addr,
            requester_id.clone(),
            None,
            Duration::from_secs(3),
        )
        .await
        .unwrap();

        // 1. Visible fleet advertises fleet_name and can_approve_joins
        let (info, verified) = conn.get_info().await.unwrap();
        assert!(!verified);
        assert!(info.fleet_visible);
        assert!(info.can_approve_joins);
        assert_eq!(info.fleet_name.as_deref(), Some("Horvo Home"));
        let fleet_id = info.fleet_id.clone().unwrap();

        // 2. Submit join request with ephemeral X25519 key
        let req_id = ferry::crypto::random_hex(16);
        let (c_secret, c_pub) = ferry::crypto::new_ephemeral_x25519();
        let c_pub_hex = hex::encode(c_pub);
        let expected_code = ferry::crypto::join_safety_code(&c_pub_hex, &fleet_id);
        let join_resp = conn
            .submit_fleet_join_request(&req_id, "Galaxy Fold", "android", &c_pub_hex)
            .await
            .unwrap();
        assert_eq!(join_resp.status, "pending");
        assert_eq!(join_resp.safety_code, expected_code);

        // 3. Approve from the approver CLI
        approver.ok(&["fleet", "approve", &req_id[..8]]);

        // 4. Poll status and decrypt the FleetBundle (key + name + known_peers)
        let status_resp = conn
            .poll_fleet_join_status(&req_id, &join_resp.status_token)
            .await
            .unwrap();
        assert_eq!(status_resp.status, "approved");
        let bundle = conn
            .decrypt_approved_fleet_bundle(&req_id, &c_secret, &status_resp)
            .unwrap();
        assert_eq!(bundle.fleet_name, "Horvo Home");
        assert!(bundle.fleet_visible);
        assert!(!bundle.known_peers.is_empty());

        // 5. Using the decrypted FleetKey, authenticate and fetch /v2/fleet/peers
        let fk = ferry::crypto::FleetKey::from_hex(&bundle.fleet_key_hex).unwrap();
        let mut authed = ferry::client::ClientConn::connect(
            addr,
            requester_id,
            Some(fk),
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        let (_, verified2) = authed.get_info().await.unwrap();
        assert!(verified2);
        let peers_resp = authed.get_fleet_peers().await.unwrap();
        assert_eq!(peers_resp.fleet_name, "Horvo Home");
        assert!(!peers_resp.peers.is_empty());

        // 6. Hiding the fleet suppresses fleet_name and blocks join requests
        approver.ok(&["fleet", "visibility", "hidden"]);
        let mut unauth = ferry::client::ClientConn::connect(
            addr,
            ferry::crypto::random_hex(16),
            None,
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        let (hidden_info, _) = unauth.get_info().await.unwrap();
        assert!(!hidden_info.fleet_visible);
        assert!(!hidden_info.can_approve_joins);
        assert_eq!(hidden_info.fleet_name, None);

        // 7. Bidirectional Fleet directory sync (POST /v2/fleet/peers):
        // Phone A registers with the hub, then Phone B syncs and learns about Phone A!
        let fk = ferry::crypto::FleetKey::from_hex(&bundle.fleet_key_hex).unwrap();
        let phone_a_id = ferry::crypto::random_hex(16);
        let phone_b_id = ferry::crypto::random_hex(16);

        let mut conn_a = ferry::client::ClientConn::connect(
            addr,
            phone_a_id.clone(),
            Some(fk.clone()),
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        let resp_a = conn_a
            .sync_fleet_peers(vec![ferry::protocol::FleetPeerInfo {
                device_id: phone_a_id.clone(),
                name: "Horvo iPhone".into(),
                platform: "ios".into(),
                endpoints: vec!["100.93.157.121:7337".into(), "192.168.50.88:7337".into()],
            }])
            .await
            .unwrap();
        assert!(resp_a.peers.iter().any(|p| p.device_id == phone_a_id));

        let mut conn_b = ferry::client::ClientConn::connect(
            addr,
            phone_b_id.clone(),
            Some(fk),
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        let resp_b = conn_b
            .sync_fleet_peers(vec![ferry::protocol::FleetPeerInfo {
                device_id: phone_b_id.clone(),
                name: "Galaxy Fold".into(),
                platform: "android".into(),
                endpoints: vec!["100.69.107.65:7337".into(), "192.168.50.173:7337".into()],
            }])
            .await
            .unwrap();
        let learned_a = resp_b
            .peers
            .iter()
            .find(|p| p.device_id == phone_a_id)
            .expect("Phone B must learn Phone A from the Fleet hub");
        assert_eq!(learned_a.name, "Horvo iPhone");
        assert!(
            learned_a
                .endpoints
                .contains(&"100.93.157.121:7337".to_owned())
        );

        // 8. Authoritative self-endpoint update: when Phone A later reports a new LAN IP,
        // the hub replaces Phone A's stale endpoint instead of keeping dead IPs forever.
        let resp_a2 = conn_a
            .sync_fleet_peers(vec![ferry::protocol::FleetPeerInfo {
                device_id: phone_a_id.clone(),
                name: "Horvo iPhone".into(),
                platform: "ios".into(),
                endpoints: vec!["100.93.157.121:7337".into(), "192.168.50.133:7337".into()],
            }])
            .await
            .unwrap();
        let updated_a = resp_a2
            .peers
            .iter()
            .find(|p| p.device_id == phone_a_id)
            .expect("Phone A present after authoritative update");
        assert!(
            updated_a
                .endpoints
                .contains(&"192.168.50.133:7337".to_owned())
        );
        assert!(
            !updated_a
                .endpoints
                .contains(&"192.168.50.88:7337".to_owned()),
            "Stale endpoint should be replaced by authoritative self-update: {:?}",
            updated_a.endpoints
        );
    });
}

#[test]
fn fleet_hub_buffers_offline_transfers_and_delivers_on_pull() {
    let hub = Node::new("mac-hub");
    let sender = Node::new("zfold-sim");
    let receiver = Node::new("iphone-sim");

    let init_out = hub.ok(&["init"]);
    let token = extract_token(&String::from_utf8_lossy(&init_out.stdout));
    sender.ok(&["join", &token]);
    receiver.ok(&["join", &token]);

    let port = free_port();
    let (_d, hub_addr_str) = hub.start_daemon(port);
    let hub_addr: std::net::SocketAddr = hub_addr_str.parse().unwrap();

    // Read identities & fleet key
    let sender_cfg: Value =
        serde_json::from_str(&fs::read_to_string(sender.home.join(".config/ferry/config.json")).unwrap())
            .unwrap();
    let fk_hex = sender_cfg["fleet_key"].as_str().unwrap().to_owned();
    let fk = ferry::crypto::FleetKey::from_hex(&fk_hex).unwrap();

    let receiver_id_json: Value = serde_json::from_str(
        &fs::read_to_string(receiver.home.join(".config/ferry/identity.json")).unwrap(),
    )
    .unwrap();
    let receiver_device_id = receiver_id_json["device_id"].as_str().unwrap().to_owned();

    let sender_id_json: Value = serde_json::from_str(
        &fs::read_to_string(sender.home.join(".config/ferry/identity.json")).unwrap(),
    )
    .unwrap();
    let sender_device_id = sender_id_json["device_id"].as_str().unwrap().to_owned();

    // Prepare a file on sender and buffer both a file and a text note on Hub for offline receiver
    let sample_file = sender.home.join("vacation.txt");
    fs::write(&sample_file, "hello from zfold via hub buffer!").unwrap();

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let mut conn = ferry::client::ClientConn::connect(
            hub_addr,
            sender_device_id,
            Some(fk.clone()),
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        let (info, verified) = conn.get_info().await.unwrap();
        assert!(verified);
        assert!(info.can_buffer, "Desktop daemon must advertise can_buffer=true by default");

        // 1. Buffer file via Hub
        let payload = ferry::client::prepare_paths(std::slice::from_ref(&sample_file)).unwrap();
        let commit = conn
            .send_payload_via_hub(
                &receiver_device_id,
                "iphone-sim",
                "zfold-sim",
                payload,
                ferry::model::Destination::default(),
                false,
            )
            .await
            .unwrap();
        assert_eq!(commit.status, "queued");
        assert_eq!(commit.saved.len(), 1);

        // 2. Buffer text (with save=true) via Hub
        let txt_resp = conn
            .send_text_via_hub(
                &receiver_device_id,
                "iphone-sim",
                "zfold-sim",
                "hub buffered note".into(),
                ferry::model::Destination::default(),
                true,
            )
            .await
            .unwrap();
        assert!(matches!(txt_resp, ferry::protocol::HubOfferResponse::Queued { .. }));

        // 3. Hub CLI status shows 2 queued items
        let hub_status = hub.ok(&["fleet", "hub", "status"]);
        assert!(
            String::from_utf8_lossy(&hub_status.stdout).contains("2 queued"),
            "stdout={}",
            String::from_utf8_lossy(&hub_status.stdout)
        );

        // 4. Receiver comes online and pulls from Hub via `ferry fleet pull --from <hub>`
        let pull_out = receiver.ok(&["fleet", "pull", "--from", &hub_addr_str]);
        assert!(
            String::from_utf8_lossy(&pull_out.stdout).contains("Delivered 2 buffered transfer"),
            "stdout={}",
            String::from_utf8_lossy(&pull_out.stdout)
        );

        // 5. Verify file arrived intact in receiver's Inbox AND Hub spool is now empty (0 queued)
        assert_eq!(
            fs::read_to_string(receiver.home.join("Ferry/Inbox/vacation.txt")).unwrap(),
            "hello from zfold via hub buffer!"
        );
        let hub_status_after = hub.ok(&["fleet", "hub", "status"]);
        assert!(
            String::from_utf8_lossy(&hub_status_after.stdout).contains("0 queued"),
            "Hub must delete bundles immediately after verified ACK: stdout={}",
            String::from_utf8_lossy(&hub_status_after.stdout)
        );
    });
}

fn wait_for_pending_id(receiver: &Node) -> String {
    for _ in 0..100 {
        let out = receiver.ok(&["pending"]);
        let stdout = String::from_utf8_lossy(&out.stdout);
        for line in stdout.lines() {
            let trimmed = line.trim();
            if !trimmed.is_empty()
                && !trimmed.starts_with("No pending")
                && let Some(id) = trimmed.split_whitespace().next()
            {
                return id.to_owned();
            }
        }
        thread::sleep(Duration::from_millis(40));
    }
    panic!("no pending transfer appeared on receiver");
}

fn read_pin_from_stdout(stdout: std::process::ChildStdout) -> String {
    use std::io::{BufRead, BufReader};
    let reader = BufReader::new(stdout);
    for line in reader.lines() {
        let line = line.unwrap();
        if let Some(pos) = line.find("LAN PIN open") {
            let tail = &line[pos..];
            if let Some(colon) = tail.rfind(':') {
                let raw = tail[colon + 1..].trim();
                let digits: String = raw.chars().filter(|c| c.is_ascii_digit()).collect();
                if digits.len() == 6 {
                    return digits;
                }
            }
        }
    }
    panic!("PIN not found in ferry invite output");
}

#[allow(dead_code)]
fn _keep_path_import(_: &Path) {}
