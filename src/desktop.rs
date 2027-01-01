use crate::protocol::OfferDecision;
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

/// Interactive fallback prompt when `policy = ask` and no Menu Bar / tray GUI is actively
/// polling the daemon. Returns `None` if headless or if the user dismissed/timed out.
pub fn prompt_incoming_offer(sender_name: &str, summary: &str) -> Option<OfferDecision> {
    if !has_gui_session() {
        return None;
    }
    if cfg!(target_os = "macos") {
        let prompt = format!("{sender_name} wants to send:\n{summary}");
        let script = format!(
            concat!(
                "set r to display dialog {} with title \"Ferry\" ",
                "buttons {{\"Decline\", \"Accept\", \"Accept & Trust\"}} ",
                "default button \"Accept & Trust\" cancel button \"Decline\" giving up after 110\n",
                "if gave up of r then return \"timeout\"\n",
                "return button returned of r"
            ),
            applescript_quote(&prompt)
        );
        let out = Command::new("osascript")
            .args(["-e", &script])
            .stdin(Stdio::null())
            .output()
            .ok()?;
        if !out.status.success() {
            // User clicked cancel button ("Decline")
            return Some(OfferDecision::Decline);
        }
        let chosen = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        return match chosen.as_str() {
            "Accept & Trust" => Some(OfferDecision::AcceptAndTrust),
            "Accept" => Some(OfferDecision::Accept),
            "Decline" => Some(OfferDecision::Decline),
            _ => None,
        };
    }

    // Linux desktop: GNOME/KDE/XFCE libnotify `notify-send` >= 0.8 supports `--action` + `--wait`
    let out = Command::new("notify-send")
        .args([
            "--app-name=Ferry",
            "--wait",
            "--expire-time=110000",
            "--action=trust=Accept & Trust",
            "--action=accept=Accept",
            "--action=decline=Decline",
            &format!("Ferry · From {sender_name}"),
            summary,
        ])
        .stdin(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    match String::from_utf8_lossy(&out.stdout).trim() {
        "trust" => Some(OfferDecision::AcceptAndTrust),
        "accept" => Some(OfferDecision::Accept),
        "decline" => Some(OfferDecision::Decline),
        _ => None,
    }
}

/// Interactive fallback prompt when a new device requests to join this Fleet and
/// no Menu Bar / tray GUI is actively polling the daemon.
pub fn prompt_fleet_join_request(
    requester_name: &str,
    platform: &str,
    fleet_name: &str,
    safety_code: &str,
) -> Option<bool> {
    if !has_gui_session() {
        return None;
    }
    let prompt = format!(
        "{requester_name} ({platform}) wants to join \"{fleet_name}\"\nVerification code: {safety_code}"
    );
    if cfg!(target_os = "macos") {
        let script = format!(
            concat!(
                "set r to display dialog {} with title \"Ferry Fleet\" ",
                "buttons {{\"Decline\", \"Approve\"}} ",
                "default button \"Approve\" cancel button \"Decline\" giving up after 110\n",
                "if gave up of r then return \"timeout\"\n",
                "return button returned of r"
            ),
            applescript_quote(&prompt)
        );
        let out = Command::new("osascript")
            .args(["-e", &script])
            .stdin(Stdio::null())
            .output()
            .ok()?;
        if !out.status.success() {
            return Some(false);
        }
        return match String::from_utf8_lossy(&out.stdout).trim() {
            "Approve" => Some(true),
            "Decline" => Some(false),
            _ => None,
        };
    }

    let out = Command::new("notify-send")
        .args([
            "--app-name=Ferry",
            "--wait",
            "--expire-time=110000",
            "--action=approve=Approve",
            "--action=decline=Decline",
            &format!("Ferry Fleet · {requester_name}"),
            &prompt,
        ])
        .stdin(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    match String::from_utf8_lossy(&out.stdout).trim() {
        "approve" => Some(true),
        "decline" => Some(false),
        _ => None,
    }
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
