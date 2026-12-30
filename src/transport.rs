use crate::{
    model::{self, Destination, Device},
    wire::{self, Action, MAX_HEADER, MAX_SIZE, Reply, Request, VERSION},
};
use anyhow::{Context, Result, bail, ensure};
use std::{
    fs::{File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Seek, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

// All untrusted file names, labels and bytes go through stdin, never a shell.
const RECEIVER: &str = r#"exec "$HOME/.local/bin/ferry" receive"#;

fn rpc(host: &str, action: Action, data: Option<File>) -> Result<Reply> {
    model::host(host)?;
    let has_body = data.is_some();
    let timeout = if has_body { 900 } else { 20 };
    let mut child = Command::new("ssh")
        .args([
            "-T",
            "-oBatchMode=yes",
            "-oStrictHostKeyChecking=yes",
            "-oForwardAgent=no",
            "-oClearAllForwardings=yes",
            "-oForwardX11=no",
            "-oConnectTimeout=7",
            "-oServerAliveInterval=10",
            "-oServerAliveCountMax=3",
            "-oControlPath=none",
            "--",
            host,
            RECEIVER,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .context("Start OpenSSH")?;
    let mut input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    let writer = thread::spawn(move || -> Result<()> {
        serde_json::to_writer(
            &mut input,
            &Request {
                version: VERSION,
                action,
            },
        )?;
        input.write_all(b"\n")?;
        if let Some(mut file) = data {
            io::copy(&mut file, &mut input)?;
        }
        input.flush()?;
        Ok(())
    });
    let reader = thread::spawn(move || -> Result<Reply> {
        let mut response = BufReader::new(output.take(MAX_HEADER + 1));
        let reply = wire::read_line(&mut response)?;
        ensure!(
            response.fill_buf()?.is_empty(),
            "Unexpected data after receipt"
        );
        Ok(reply)
    });
    let start = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if start.elapsed() > Duration::from_secs(timeout) {
            let _ = child.kill();
            let _ = child.wait();
            bail!("SSH timed out. Check the destination before retrying.");
        }
        thread::sleep(Duration::from_millis(20));
    };
    let written = writer
        .join()
        .map_err(|_| anyhow::anyhow!("Sender failed"))?;
    let reply = reader
        .join()
        .map_err(|_| anyhow::anyhow!("Receipt reader failed"))?;
    ensure!(
        status.success(),
        "SSH session with {host} failed ({status}). Check access and the remote ~/.local/bin/ferry installation."
    );
    let response = reply.context("No valid receipt from Ferry")?;
    if let Reply::Refused(message) = response {
        bail!(
            "Receiver: {}",
            message
                .chars()
                .filter(|ch| !ch.is_control())
                .collect::<String>()
        );
    }
    written?;
    Ok(response)
}

pub fn pair(name: &str, host: &str, default: Destination) -> Result<Device> {
    model::alias(name)?;
    let Reply::Info {
        version,
        folders,
        temporary,
    } = rpc(host, Action::Info, None)?
    else {
        bail!("Expected a device description")
    };
    ensure!(version == VERSION, "Update Ferry on both devices");
    let d = Device {
        name: name.into(),
        host: host.into(),
        folders,
        temporary,
        default,
    };
    d.check()?;
    Ok(d)
}

pub struct Source {
    pub name: String,
    pub size: u64,
    file: File,
}

impl Source {
    pub fn open(path: &Path) -> Result<Self> {
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .context("Expected a UTF-8 file name")?
            .to_owned();
        wire::valid_filename(&name)?;
        ensure!(
            path.symlink_metadata()?.is_file(),
            "Only regular files can be sent"
        );
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)?;
        let meta = file.metadata()?;
        ensure!(meta.is_file(), "Only regular files can be sent");
        ensure!(
            meta.len() <= MAX_SIZE,
            "{name} exceeds the 1 GiB file limit"
        );
        Ok(Self {
            name,
            size: meta.len(),
            file,
        })
    }

    pub fn send(mut self, device: &Device, destination: Destination) -> Result<()> {
        let hash = wire::copy_and_hash(&mut self.file, io::sink(), self.size)?;
        self.file.rewind()?;
        let action = Action::Put {
            name: self.name.clone(),
            size: self.size,
            sha256: hash.clone(),
            destination: destination.clone(),
        };
        let reply = rpc(&device.host, action, Some(self.file))?;
        let Reply::Saved {
            name,
            size,
            sha256,
            expires,
        } = reply
        else {
            bail!("Missing delivery receipt")
        };
        ensure!(
            name == self.name
                && size == self.size
                && sha256 == hash
                && expires.is_some() == matches!(destination, Destination::Temporary(_)),
            "Incorrect receipt. Check the receiver."
        );
        println!(
            "Sent {name} → {} · {} · {size} bytes · SHA-256 verified",
            device.name,
            destination.label()
        );
        Ok(())
    }
}
