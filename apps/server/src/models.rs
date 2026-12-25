use serde::{Deserialize, Serialize};

use crate::config::NetworkMode;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Account {
    pub id: String,
    pub email: String,
    pub display_name: String,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthTokens {
    pub token_type: &'static str,
    pub access_token: String,
    pub access_expires_at: i64,
    pub refresh_token: String,
    pub refresh_expires_at: i64,
    pub account: Account,
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub computer_id: Option<String>,
    pub name: String,
    pub platform: String,
    pub device_role: String,
    pub cross_platform: bool,
    pub os_version: String,
    pub gpu: String,
    pub sanser_version: String,
    pub protocol_version: i64,
    pub online: bool,
    pub streaming: bool,
    pub pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub route_address: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network_quality: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latency_ms: Option<i64>,
    pub codecs: Vec<String>,
    pub native_transport: bool,
    pub webrtc: bool,
    pub audio: bool,
    pub gamepad: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_seen_at: Option<i64>,
    /// Opt-in LAN wake information reported by the host; absent when not shared.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wake_on_lan: Option<WakeOnLan>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WakeOnLan {
    pub interfaces: Vec<WakeInterface>,
    pub updated_at: i64,
}

/// One wired or Wi-Fi adapter that can receive a magic packet.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WakeInterface {
    /// Lower-case, colon-separated EUI-48 address.
    pub mac_address: String,
    /// The adapter's IPv4 address and prefix let a requester tell whether it
    /// shares that LAN; the broadcast address is the magic packet target.
    pub ipv4_address: String,
    pub prefix_length: u8,
    pub broadcast_address: String,
}

/// One row of the account access log, derived from `connection_sessions`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryEntry {
    pub id: String,
    pub requester_device_id: String,
    pub requester_name: String,
    pub requester_platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requester_computer_id: Option<String>,
    pub host_device_id: String,
    pub host_name: String,
    pub host_platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_computer_id: Option<String>,
    pub state: String,
    pub access_mode: SessionAccess,
    /// `direct`, `relay`, or absent when media never started.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub route: Option<&'static str>,
    pub shared_view: bool,
    pub started_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub connected_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_seconds: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_reason: Option<String>,
    /// What the session achieved, when either side reported it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quality: Option<SessionQuality>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionQuality {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fps: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delivered_mbps: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub budget_mbps: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ceiling_mbps: Option<f32>,
    pub seconds: i32,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectionSession {
    pub id: String,
    pub requester_device_id: String,
    pub host_device_id: String,
    pub state: String,
    pub access_mode: SessionAccess,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sharing_id: Option<String>,
    pub network_mode: NetworkMode,
    pub quality_profile: String,
    pub requested_codec: String,
    /// The requester's own Custom settings; only with `qualityProfile: custom`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requested_stream: Option<RequestedStream>,
    /// The viewer asked for ultra low latency pacing with any profile.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub ultra_low_latency: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_transport: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accepted_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requester_ready_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disconnect_reason: Option<String>,
    /// Set when the requester is a guest without an account.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub guest: Option<SessionGuest>,
    /// Restricted screen region for a friend connection, in 0..10000 display units.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shared_region: Option<SharedRegion>,
}

/// Screen region shared with a friend, in 0..10000 normalized display units.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SharedRegion {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RequestedStream {
    pub resolution: String,
    pub fps: i32,
    pub bitrate_mbps: i32,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionGuest {
    #[serde(skip)]
    pub grant_id: String,
    pub name: String,
    /// A friend's account, not a one-time code.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub friend: bool,
}

#[derive(Debug, Clone, Copy, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SessionAccess {
    #[default]
    Control,
    ViewOnly,
}

impl SessionAccess {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Control => "control",
            Self::ViewOnly => "view-only",
        }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharingGroup {
    pub id: String,
    pub host_device_id: String,
    pub state: String,
    pub max_viewers: i16,
    pub network_mode: NetworkMode,
    pub quality_profile: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub members: Vec<SharingMember>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharingMember {
    pub id: String,
    pub viewer_device_id: String,
    pub state: String,
    pub access_mode: SessionAccess,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<i64>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Page<T> {
    pub items: Vec<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventEnvelope {
    pub id: String,
    #[serde(skip_serializing)]
    pub user_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(rename = "type")]
    pub event_type: String,
    pub payload: serde_json::Value,
    pub created_at: i64,
}
