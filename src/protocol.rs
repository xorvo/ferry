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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_name: Option<String>,
    #[serde(default)]
    pub fleet_visible: bool,
    #[serde(default)]
    pub can_approve_joins: bool,
    #[serde(default)]
    pub can_buffer: bool,
    #[serde(default)]
    pub ips: Vec<String>,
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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status_token: Option<String>,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upload_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clipboard: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub saved_as: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_token: Option<String>,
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OfferDecision {
    Accept,
    AcceptAndTrust,
    Decline,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingOfferSummary {
    pub transfer_id: String,
    pub sender_device_id: String,
    pub sender_name: String,
    pub kind: OfferKind,
    pub summary: String,
    pub destination: String,
    pub item_count: usize,
    pub total_bytes: u64,
    pub created_at: u64,
    pub expires_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecentReceived {
    pub id: String,
    pub timestamp: u64,
    pub sender_name: String,
    pub kind: OfferKind,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub size: u64,
    pub destination: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveTransferProgress {
    pub transfer_id: String,
    pub sender_name: String,
    pub current_file: String,
    pub bytes_received: u64,
    pub total_bytes: u64,
    pub bytes_per_second: u64,
    pub item_index: usize,
    pub total_items: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetPeerInfo {
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub endpoints: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetBundle {
    pub fleet_key_hex: String,
    pub fleet_name: String,
    #[serde(default = "default_true")]
    pub fleet_visible: bool,
    #[serde(default)]
    pub known_peers: Vec<FleetPeerInfo>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetPeersResponse {
    pub fleet_name: String,
    pub fleet_visible: bool,
    pub peers: Vec<FleetPeerInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetPeersSyncRequest {
    #[serde(default)]
    pub peers: Vec<FleetPeerInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetJoinRequest {
    pub request_id: String,
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub client_ephemeral_pub: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetJoinRequestResponse {
    pub status: String,
    pub request_id: String,
    pub status_token: String,
    pub safety_code: String,
    pub poll_after_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetJoinStatusResponse {
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_ephemeral_pub: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub salt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nonce: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ciphertext: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingJoinSummary {
    pub request_id: String,
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub safety_code: String,
    pub created_at: u64,
    pub expires_at: u64,
}

// MARK: - Fleet Hub Buffer Protocol (/v2/hub/...)

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubOfferRequest {
    pub target_device_id: String,
    #[serde(default)]
    pub target_name: String,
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
pub enum HubOfferResponse {
    Accepted {
        bundle_id: String,
        upload_token: String,
        expires_at: u64,
    },
    Queued {
        bundle_id: String,
        expires_at: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubCommitResponse {
    pub status: String,
    pub bundle_id: String,
    pub expires_at: u64,
    #[serde(default)]
    pub saved: Vec<SavedItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubBundleItem {
    pub index: usize,
    pub path: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubBundleSummary {
    pub bundle_id: String,
    pub target_device_id: String,
    #[serde(default)]
    pub target_name: String,
    pub sender_device_id: String,
    pub sender_name: String,
    #[serde(default)]
    pub destination: Destination,
    pub kind: OfferKind,
    #[serde(default)]
    pub root_name: Option<String>,
    #[serde(default)]
    pub empty_dirs: Vec<String>,
    #[serde(default)]
    pub items: Vec<HubBundleItem>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub save: bool,
    pub total_bytes: u64,
    pub created_at: u64,
    pub expires_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubPendingResponse {
    pub hub_name: String,
    #[serde(default)]
    pub bundles: Vec<HubBundleSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubQueueItemSummary {
    pub bundle_id: String,
    pub sender_name: String,
    pub target_device_id: String,
    pub target_name: String,
    pub summary: String,
    pub total_bytes: u64,
    pub created_at: u64,
    pub expires_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonStateSnapshot {
    pub device_id: String,
    pub name: String,
    pub port: u16,
    pub policy: Policy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_name: Option<String>,
    #[serde(default = "default_true")]
    pub fleet_visible: bool,
    #[serde(default = "default_true")]
    pub can_approve_joins: bool,
    #[serde(default = "default_true")]
    pub fleet_hub: bool,
    #[serde(default)]
    pub hub_queued_count: usize,
    #[serde(default)]
    pub hub_queued_bytes: u64,
    #[serde(default)]
    pub hub_queued_bundles: Vec<HubQueueItemSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fleet_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_invite_pin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite_expires_at: Option<u64>,
    pub local_ips: Vec<String>,
    pub folders: Vec<String>,
    pub inbox_path: String,
    pub pending_offers: Vec<PendingOfferSummary>,
    #[serde(default)]
    pub pending_join_requests: Vec<PendingJoinSummary>,
    #[serde(default)]
    pub active_transfers: Vec<ActiveTransferProgress>,
    pub recent_received: Vec<RecentReceived>,
}

/// Local CLI / Menu Bar <-> daemon control protocol over ~/.config/ferry/control.sock
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum ControlRequest {
    Ping,
    OpenInvite {
        ttl_secs: u64,
    },
    CloseInvite,
    Reload,
    GetState {
        #[serde(default)]
        gui_client: bool,
    },
    RespondOffer {
        transfer_id: String,
        decision: OfferDecision,
    },
    RespondJoinRequest {
        request_id: String,
        approve: bool,
    },
    SetPolicy {
        policy: Policy,
    },
    UpdateFleetConfig {
        #[serde(default)]
        fleet_name: Option<String>,
        #[serde(default)]
        fleet_visible: Option<bool>,
        #[serde(default)]
        can_approve_joins: Option<bool>,
        #[serde(default)]
        fleet_hub: Option<bool>,
        #[serde(default)]
        create_if_missing: bool,
    },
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
        #[serde(default, skip_serializing_if = "Option::is_none")]
        fleet_token: Option<String>,
    },
    State(Box<DaemonStateSnapshot>),
    OfferResolved {
        transfer_id: String,
        decision: OfferDecision,
    },
    Error {
        message: String,
    },
}
