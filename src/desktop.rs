use anyhow::{Result, bail};
use std::{
    env,
    io::Write,
    process::{Command, Stdio},
};

pub fn has_gui_session() -> bool {
    if cfg!(target_os = "macos") {
        // SSH sessions without Aqua lack LaunchServices GUI unless locally logged in;
        // pbcopy / osascript still work in Aqua LaunchAgents & local terminals.
        env::var_os("SSH_CONNECTION").is_none()
    } else {
        env::var_os("WAYLAND_DISPLAY").is_some() || env::var_os("DISPLAY").is_some()
    }
}

pub fn read_clipboard() -> Result<String> {
    if cfg!(target_os = "macos") {
        let out = Command::new("pbpaste").output()?;
        if out.status.success() {
            return Ok(String::from_utf8(out.stdout)?);
        }
        bail!("pbpaste failed");
    }
    for (bin, args) in [
        ("wl-paste", &["--no-newline"][..]),
        ("xclip", &["-o", "-selection", "clipboard"][..]),
        ("xsel", &["-ob"][..]),
    ] {
        if let Ok(out) = Command::new(bin).args(args).output()
            && out.status.success()
        {
            return Ok(String::from_utf8(out.stdout)?);
        }
    }
    bail!("No clipboard tool available (install wl-clipboard, xclip, or xsel)")
}

pub fn write_clipboard(text: &str) -> bool {
    if !has_gui_session() {
        return false;
    }
    if cfg!(target_os = "macos") {
        return pipe_to_cmd("pbcopy", &[], text);
    }
    for (bin, args) in [
        ("wl-copy", &[][..]),
        ("xclip", &["-selection", "clipboard"][..]),
        ("xsel", &["-ib"][..]),
    ] {
        if pipe_to_cmd(bin, args, text) {
            return true;
        }
    }
    false
}

fn pipe_to_cmd(bin: &str, args: &[&str], text: &str) -> bool {
    let Ok(mut child) = Command::new(bin)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    if let Some(mut stdin) = child.stdin.take()
        && stdin.write_all(text.as_bytes()).is_err()
    {
        let _ = child.kill();
        let _ = child.wait();
        return false;
    }
    child.wait().is_ok_and(|s| s.success())
}

pub fn notify(title: &str, body: &str) {
    if !has_gui_session() {
        return;
    }
    if cfg!(target_os = "macos") {
        let script = format!(
            "display notification {} with title {}",
            applescript_quote(body),
            applescript_quote(title)
        );
        let _ = Command::new("osascript")
            .args(["-e", &script])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    } else {
        let _ = Command::new("notify-send")
            .args(["--app-name=Ferry", title, body])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }
}

fn applescript_quote(s: &str) -> String {
    let clean: String = s
        .chars()
        .filter(|c| !c.is_control())
        .take(200)
        .flat_map(|c| match c {
            '"' => vec!['\\', '"'],
            '\\' => vec!['\\', '\\'],
            other => vec![other],
        })
        .collect();
    format!("\"{clean}\"")
}

pub fn clipboard_status() -> &'static str {
    if !has_gui_session() {
        return "headless (no GUI session)";
    }
    if cfg!(target_os = "macos") {
        return "pbcopy/pbpaste";
    }
    for bin in ["wl-copy", "xclip", "xsel"] {
        if Command::new("which")
            .arg(bin)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
        {
            return bin;
        }
    }
    "unavailable"
}
