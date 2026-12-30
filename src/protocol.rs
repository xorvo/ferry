use crate::model::{Destination, Policy};
use serde::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u8 = 2;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InfoResponse {
    pub version: u8,
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub cert_fp: String,
    pub fleet_id: Option<String>,
    pub folders: Vec<String>,
    pub temporary: bool,
    pub policy: Policy,
    #[serde(default)]
    pub inviting: bool,
    #[serde(default)]
    pub server_proof: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OfferKind {
    Files,
    Folder,
    Text,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfferItem {
    pub path: String,
    pub size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfferRequest {
    pub sender_name: String,
    #[serde(default)]
    pub destination: Destination,
    pub kind: OfferKind,
    #[serde(default)]
    pub root_name: Option<String>,
    #[serde(default)]
    pub empty_dirs: Vec<String>,
    #[serde(default)]
    pub items: Vec<OfferItem>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub save: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum OfferResponse {
    Accepted {
        transfer_id: String,
        upload_token: String,
    },
    Completed {
        clipboard: bool,
        saved_as: Option<String>,
    },
    Pending {
        transfer_id: String,
        poll_after_ms: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ItemUploadResponse {
    pub index: usize,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommitItem {
    pub index: usize,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommitRequest {
    pub items: Vec<CommitItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SavedItem {
    pub requested: String,
    pub saved_as: String,
    pub size: u64,
    pub sha256: String,
    pub expires: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommitResponse {
    pub status: String,
    pub saved: Vec<SavedItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransferStatusResponse {
    pub status: String,
    #[serde(default)]
    pub upload_token: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JoinStartRequest {
    pub device_id: String,
    pub name: String,
    pub client_ephemeral_pub: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JoinStartResponse {
    pub session_id: String,
    pub server_ephemeral_pub: String,
    pub salt: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JoinFinishRequest {
    pub session_id: String,
    pub client_mac: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JoinFinishResponse {
    pub nonce: String,
    pub ciphertext: String,
    pub server_mac: String,
    pub fleet_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ErrorResponse {
    pub error: String,
}

/// Local CLI <-> daemon control protocol over ~/.config/ferry/control.sock
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum ControlRequest {
    Ping,
    OpenInvite { ttl_secs: u64 },
    CloseInvite,
    Reload,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum ControlResponse {
    Ok {
        port: u16,
        device_id: String,
    },
    InviteOpened {
        pin: String,
        expires_at: u64,
        port: u16,
    },
    Error {
        message: String,
    },
}
