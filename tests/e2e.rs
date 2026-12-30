use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::{Child, Command, Output, Stdio},
    thread,
    time::Duration,
};
use tempfile::TempDir;

const BIN: &str = env!("CARGO_BIN_EXE_ferry");

struct Cluster {
    _root: TempDir,
    sender: PathBuf,
    receiver: PathBuf,
}

struct Worker(Child);
impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Cluster {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let sender = root.join("send home");
        let receiver = root.join("receive home");
        fs::create_dir(&sender).unwrap();
        fs::create_dir_all(receiver.join(".local/bin")).unwrap();
        symlink(BIN, receiver.join(".local/bin/ferry")).unwrap();
        // Replace just the SSH hop. Exercise two actual, isolated processes,
        // including argument boundaries, the installed path and their on-disk state.
        let ssh = sender.join("ssh");
        fs::write(
            &ssh,
            r#"#!/bin/sh
set -eu
test "$1" = -T
while test "$1" != --; do shift; done
test "$#" -eq 3
test "$2" = user@host
test "$3" = 'exec "$HOME/.local/bin/ferry" receive'
export HOME="$OTHER_HOME"
exec sh -c "$3"
"#,
        )
        .unwrap();
        fs::set_permissions(ssh, fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            _root: tmp,
            sender,
            receiver,
        }
    }

    fn cmd(&self, home: &Path) -> Command {
        let mut c = Command::new(BIN);
        c.env("HOME", home)
            .env("OTHER_HOME", &self.receiver)
            .env("PATH", format!("{}:/usr/bin:/bin", self.sender.display()))
            .current_dir(home);
        c
    }

    fn run(&self, home: &Path, args: &[&str], success: bool) -> Output {
        let result = self.cmd(home).args(args).output().unwrap();
        assert_eq!(result.status.success(), success, "{args:?}: {result:?}");
        result
    }
    fn sender(&self, args: &[&str]) {
        self.run(&self.sender, args, true);
    }
    fn target(&self, args: &[&str]) {
        self.run(&self.receiver, args, true);
    }
    fn fails(&self, args: &[&str]) {
        self.run(&self.sender, args, false);
    }
    fn pair(&self) {
        self.sender(&["pair", "home", "user@host"]);
    }
    fn worker(&self) -> Worker {
        let w = Worker(self.cmd(&self.receiver).arg("maintain").spawn().unwrap());
        for _ in 0..100 {
            let result = self.run(&self.receiver, &["status"], true);
            if String::from_utf8(result.stdout)
                .unwrap()
                .contains("enabled")
            {
                return w;
            }
            thread::sleep(Duration::from_millis(20));
        }
        panic!("worker never started")
    }
    fn raw(&self, bytes: &[u8]) -> Value {
        let mut c = self
            .cmd(&self.receiver)
            .arg("receive")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let _ = c.stdin.take().unwrap().write_all(bytes);
        let out = c.wait_with_output().unwrap();
        serde_json::from_slice(&out.stdout).unwrap()
    }
    fn expire_now(&self) {
        let leases = self.receiver.join(".config/ferry/leases");
        for entry in fs::read_dir(&leases).unwrap() {
            let path = entry.unwrap().path();
            let mut record: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            record["expires"] = json!(0);
            fs::write(path, serde_json::to_vec(&record).unwrap()).unwrap();
        }
        self.target(&["clean"]);
        assert_eq!(fs::read_dir(leases).unwrap().count(), 0);
    }
}

#[test]
fn real_files_multiple_empty_unicode_and_no_shell_expansion() {
    let c = Cluster::new();
    let file = "京都 '$(touch marker).bin";
    let bytes: Vec<_> = (0..=255u8).cycle().take(1024 * 1024 + 3).collect();
    fs::write(c.sender.join(file), &bytes).unwrap();
    fs::write(c.sender.join("zero"), []).unwrap();
    c.pair();
    c.sender(&["devices", "--check"]);
    c.sender(&["send", file, "--to", "home", "--dry-run"]);
    let inbox = c.receiver.join("Ferry/Inbox");
    assert!(!inbox.exists());
    c.sender(&["send", file, "zero", "--to", "home"]);
    assert_eq!(fs::read(inbox.join(file)).unwrap(), bytes);
    assert_eq!(
        fs::metadata(inbox.join(file)).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(fs::metadata(inbox.join("zero")).unwrap().len(), 0);
    assert!(!c.receiver.join("marker").exists());
    assert!(!c.sender.join("marker").exists());
    fs::write(c.sender.join(file), "different").unwrap();
    c.fails(&["send", file, "--to", "home"]);
    assert_eq!(fs::read(inbox.join(file)).unwrap(), bytes);
    assert_eq!(fs::read_dir(inbox).unwrap().count(), 2);
    c.sender(&["forget", "home"]);
    c.fails(&["send", file, "--to", "home"]);
}

#[test]
fn named_destinations_enforced_by_receiver() {
    let c = Cluster::new();
    let work = c.receiver.join("Work Files");
    fs::create_dir(&work).unwrap();
    c.target(&["allow", "Work", "Work Files"]);
    c.pair();
    fs::write(c.sender.join("file"), "hello").unwrap();
    c.sender(&["send", "file", "--to", "home", "--folder", "Work"]);
    assert_eq!(fs::read_to_string(work.join("file")).unwrap(), "hello");
    c.sender(&["send", "file", "--to", "home"]);
    assert!(c.receiver.join("Ferry/Inbox/file").is_file());
    c.target(&["disallow", "Work"]);
    fs::write(c.sender.join("new"), "hello").unwrap();
    c.fails(&["send", "new", "--to", "home", "--folder", "Work"]);
    assert!(!work.join("new").exists());
    c.fails(&["send", "file", "--to", "home", "--folder", "../outside"]);
    c.fails(&[
        "send", "file", "--to", "home", "--folder", "Work", "--temp", "1h",
    ]);
}

#[test]
fn timed_receipts_expire_only_unchanged_files() {
    let c = Cluster::new();
    let worker = c.worker();
    c.pair();
    let temp = c.receiver.join("Ferry/Temporary");
    for name in ["old", "edited", "moved", "replaced"] {
        fs::write(c.sender.join(name), "original").unwrap();
        c.sender(&["send", name, "--to", "home", "--temp", "15m"]);
    }
    fs::write(temp.join("edited"), "new content").unwrap();
    fs::rename(temp.join("moved"), temp.join("keep")).unwrap();
    fs::remove_file(temp.join("replaced")).unwrap();
    symlink(temp.join("keep"), temp.join("replaced")).unwrap();
    c.target(&["clean"]);
    assert!(temp.join("old").is_file());
    c.expire_now();
    assert!(!temp.join("old").exists());
    assert_eq!(
        fs::read_to_string(temp.join("edited")).unwrap(),
        "new content"
    );
    assert!(temp.join("replaced").is_symlink());
    assert_eq!(fs::read_to_string(temp.join("keep")).unwrap(), "original");
    drop(worker);
    c.fails(&["send", "old", "--to", "home", "--temp", "1h"]);
    assert!(!temp.join("old").exists());
}

fn put(name: &str, size: u64, bytes: &[u8]) -> Vec<u8> {
    let req = json!({"version":1,"action":{"put":{"name":name,"size":size,
        "sha256":format!("{:x}",Sha256::digest(b"abc")),"destination":{"folder":"Inbox"}}}});
    let mut data = format!("{req}\n").into_bytes();
    data.extend_from_slice(bytes);
    data
}

#[test]
fn rejects_traversal_corruption_interruption_and_oversized_requests() {
    let c = Cluster::new();
    for name in [
        "../escape",
        "/absolute",
        "..",
        ".ssh",
        "a/b",
        "a\\b",
        "\n",
        "x\u{1b}[0m",
        "",
    ] {
        assert!(c.raw(&put(name, 3, b"abc"))["refused"].is_string());
    }
    for request in [
        put("bad", 4, b"abc"),
        put("bad", 3, b"abcx"),
        put("bad", 3, b"xyz"),
        put("bad", 1_073_741_825, b""),
        vec![b'x'; 8193],
        b"{\"version\":2,\"action\":\"info\"}\n".to_vec(),
    ] {
        assert!(c.raw(&request)["refused"].is_string());
    }
    let inbox = c.receiver.join("Ferry/Inbox");
    assert_eq!(fs::read_dir(&inbox).unwrap().count(), 0);
    assert!(!c.receiver.join("Ferry/escape").exists());
}

#[test]
fn no_follow_and_no_untrusted_host_arguments() {
    let c = Cluster::new();
    for host in ["-oProxyCommand=bad", "x;bad", "name@-oBad", "a b", "a\nb"] {
        c.fails(&["pair", "bad", host]);
    }
    c.pair();
    fs::write(c.sender.join("data"), "secret").unwrap();
    symlink("data", c.sender.join("link")).unwrap();
    c.fails(&["send", "link", "--to", "home"]);
    c.fails(&["send", "data", "missing", "--to", "home"]);
    assert!(!c.receiver.join("Ferry").exists());
    symlink(&c.sender, c.receiver.join("Ferry")).unwrap();
    c.fails(&["send", "data", "--to", "home"]);
    assert!(!c.sender.join("Inbox").exists());
}

#[test]
fn simultaneous_status_probes_cannot_advertise_a_missing_worker() {
    let c = Cluster::new();
    c.target(&["status"]);
    let probe = fs::File::open(c.receiver.join(".config/ferry/expiry.lock")).unwrap();
    probe.lock_shared().unwrap();
    let response = c.raw(b"{\"version\":1,\"action\":\"info\"}\n");
    assert_eq!(response["info"]["temporary"], false);
}

#[test]
fn missing_or_forged_receipts_do_not_report_success() {
    let c = Cluster::new();
    c.pair();
    fs::write(c.sender.join("test"), "abc").unwrap();
    let ssh = c.sender.join("ssh");
    for reply in [
        "",
        "not JSON",
        r#"{"saved":{"name":"test","size":3,"sha256":"wrong","expires":null}}"#,
    ] {
        fs::write(
            &ssh,
            format!("#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '{reply}'\n"),
        )
        .unwrap();
        let result = c.run(&c.sender, &["send", "test", "--to", "home"], false);
        assert!(result.stdout.is_empty());
    }
}

#[test]
fn two_writers_cannot_overwrite_each_other() {
    let c = Cluster::new();
    let send = || {
        c.cmd(&c.sender)
            .args(["send", "sample", "--to", "home"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap()
    };
    c.pair();
    fs::write(c.sender.join("sample"), "race").unwrap();
    let mut a = send();
    let mut b = send();
    assert_ne!(a.wait().unwrap().success(), b.wait().unwrap().success());
    assert_eq!(
        fs::read_to_string(c.receiver.join("Ferry/Inbox/sample")).unwrap(),
        "race"
    );
}
