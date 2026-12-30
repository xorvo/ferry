// One bounded JSON request line, then exactly the declared bytes and EOF.
// The receiver sends a single bounded JSON response after the commit.
use crate::model::Destination;
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use std::io::{BufRead, Read, Write};

pub const VERSION: u8 = 1;
pub const MAX_SIZE: u64 = 1024 * 1024 * 1024;
pub const MAX_HEADER: u64 = 8192;

#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub version: u8,
    pub action: Action,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Info,
    Put {
        name: String,
        size: u64,
        sha256: String,
        destination: Destination,
    },
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Reply {
    Info {
        version: u8,
        folders: Vec<String>,
        temporary: bool,
    },
    Saved {
        name: String,
        size: u64,
        sha256: String,
        expires: Option<u64>,
    },
    Refused(String),
}

pub fn valid_filename(name: &str) -> Result<()> {
    ensure!(
        !name.is_empty()
            && name.len() <= 255
            && !name.starts_with('.')
            && !name.contains(['/', '\\'])
            && !name.chars().any(|c| c.is_control()
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')),
        "Expected a visible UTF-8 file name without separators or control characters"
    );
    Ok(())
}

pub fn read_line<T: DeserializeOwned>(input: &mut impl BufRead) -> Result<T> {
    let mut line = Vec::new();
    let n = input.take(MAX_HEADER).read_until(b'\n', &mut line)?;
    ensure!(
        n != 0 && line.last() == Some(&b'\n'),
        "Missing or oversized Ferry protocol message"
    );
    Ok(serde_json::from_slice(&line)?)
}

pub fn copy_and_hash(mut input: impl Read, mut out: impl Write, size: u64) -> Result<String> {
    let mut remaining = size;
    let mut buf = [0u8; 64 * 1024];
    let mut hash = Sha256::new();
    while remaining > 0 {
        let len = remaining.min(buf.len() as u64) as usize;
        input.read_exact(&mut buf[..len])?;
        hash.update(&buf[..len]);
        out.write_all(&buf[..len])?;
        remaining -= len as u64;
    }
    ensure!(input.read(&mut buf[..1])? == 0, "More bytes than declared");
    Ok(format!("{:x}", hash.finalize()))
}
