use serde::{Deserialize, Serialize};
use zeroize::Zeroize;

pub const SANSER_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const PROTOCOL_VERSION: u8 = 2;

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub enum EngineKind {
    Host,
    Client,
    LocalServer,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum NetworkMode {
    Auto,
    #[serde(rename = "direct", alias = "directonly")]
    DirectOnly,
    Relay,
    Manual,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum VideoCodec {
    Auto,
    H264,
    Hevc,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
#[allow(dead_code, clippy::struct_excessive_bools)]
pub struct LaunchEngineRequest {
    #[serde(default)]
    pub ultra_low_latency: bool,
    pub kind: EngineKind,
    pub session_id: Option<String>,
    #[serde(default)]
    pub sharing_id: Option<String>,
    #[serde(default)]
    pub sharing_viewer_id: Option<String>,
    pub address: Option<String>,
    pub port: Option<u16>,
    pub codec: VideoCodec,
    pub fps: u16,
    pub bitrate_kbps: u32,
    pub width: u16,
    pub height: u16,
    pub network_mode: NetworkMode,
    #[serde(default)]
    pub audio_enabled: bool,
    #[serde(default)]
    pub audio_muted: bool,
    #[serde(default)]
    pub input_enabled: bool,
    #[serde(default)]
    pub clipboard_enabled: bool,
    /// Host engine only: black, capture-excluded overlay on the host's own
    /// monitors during a one-to-one session. Sourced from local host
    /// preferences; the viewer has no field that reaches this.
    #[serde(default)]
    pub privacy_screen: bool,
    #[serde(default)]
    pub privacy_block_input: bool,
    /// Host engine only: applications hidden from capture and not usable
    /// remotely (macOS bundle IDs, Windows executable names). Sourced from
    /// local host preferences; the viewer has no field that reaches this.
    #[serde(default)]
    pub blocked_apps: Vec<String>,
    /// Host engine only: restricted screen region (0..10000 display units)
    /// where both host and friend operate together.
    #[serde(default)]
    pub shared_region: Option<SharedRegion>,
    #[serde(default)]
    pub relative_mouse: bool,
    #[serde(default)]
    pub session_token: Option<String>,
    /// Floating panel language, read from saved preferences by the app; the page cannot set it.
    #[serde(skip)]
    pub panel_english: bool,
    #[serde(default)]
    pub udp_connect: Option<String>,
    #[serde(default)]
    pub udp_bind_port: Option<u16>,
    #[serde(default)]
    pub relay: bool,
    #[serde(skip)]
    pub relay_transport: Option<String>,
    #[serde(skip)]
    pub direct_probe: Option<sanser_p2p::ProbeStatistics>,
    #[serde(skip)]
    pub direct_attempt_id: Option<String>,
    #[serde(default)]
    pub wire_protocol: Option<String>,
    #[serde(default)]
    pub direct_check: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedRegion {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

impl Drop for LaunchEngineRequest {
    fn drop(&mut self) {
        if let Some(token) = self.session_token.as_mut() {
            token.zeroize();
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CapabilityState {
    Available,
    Unavailable,
    Planned,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Capability {
    pub state: CapabilityState,
    pub reason: Option<String>,
}

impl Capability {
    pub fn available() -> Self {
        Self {
            state: CapabilityState::Available,
            reason: None,
        }
    }

    pub fn unavailable(reason: impl Into<String>) -> Self {
        Self {
            state: CapabilityState::Unavailable,
            reason: Some(reason.into()),
        }
    }

    pub fn planned(reason: impl Into<String>) -> Self {
        Self {
            state: CapabilityState::Planned,
            reason: Some(reason.into()),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(clippy::struct_excessive_bools)]
pub struct RuntimeCapabilities {
    pub desktop_shell: Capability,
    pub secure_storage: Capability,
    pub host_engine: Capability,
    pub client_engine: Capability,
    pub local_server: Capability,
    pub local_discovery: Capability,
    pub web_rtc: Capability,
    pub native_direct: Capability,
    pub native_snv2: Capability,
    pub gamepad: Capability,
    pub clipboard: Capability,
    pub p2p_v2: Capability,
    pub cross_platform_host: bool,
    pub cross_platform_client: bool,
    pub multi_viewer_host: bool,
    pub host_audio: bool,
    pub client_audio: bool,
    pub host_codecs: Vec<VideoCodec>,
    pub client_codecs: Vec<VideoCodec>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(clippy::struct_excessive_bools)]
pub struct EngineStatus {
    pub kind: EngineKind,
    pub session_id: Option<uuid::Uuid>,
    pub installed: bool,
    pub running: bool,
    pub process_id: Option<u32>,
    pub video_received: bool,
    pub user_closed: bool,
    pub last_error: Option<String>,
    pub startup_failure: Option<NativeStartupFailure>,
    pub route_failure: Option<NativeRouteFailure>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum NativeRouteFailure {
    PeerTimeout,
    RelayLost,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SharingPeerStatus {
    pub viewer_id: uuid::Uuid,
    pub ready: bool,
    pub running: bool,
    pub video_state: SharingVideoState,
    pub stop_reason: u8,
    pub pauses: u64,
    pub backoff_ms: u32,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum SharingVideoState {
    Active,
    Paused,
    Probing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum NativeStartupFailure {
    NoUdp,
    UnexpectedPeer,
    NoVideo,
    AuthRejected,
    IncompleteVideo,
    DecodeFailed,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeStatus {
    pub platform: String,
    pub version: &'static str,
    pub protocol_version: u8,
    pub capabilities: RuntimeCapabilities,
    pub engines: Vec<EngineStatus>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum QualityProfile {
    Auto,
    Competitive,
    Balanced,
    Quality,
    Custom,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Resolution {
    Auto,
    #[serde(rename = "720p")]
    P720,
    #[serde(rename = "1080p")]
    P1080,
    #[serde(rename = "1440p")]
    P1440,
    #[serde(rename = "2160p")]
    P2160,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StreamPreferences {
    pub profile: QualityProfile,
    pub codec: VideoCodec,
    pub resolution: Resolution,
    pub fps: u16,
    pub bitrate_mbps: f64,
    /// Latest-frame pacing with any profile. Older files do not have it.
    #[serde(default)]
    pub ultra_low_latency: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)]
pub struct HostPreferences {
    pub auto_online: bool,
    pub auto_accept_own_devices: bool,
    #[serde(default = "default_direct_udp_port")]
    pub direct_udp_port: u16,
    pub audio_enabled: bool,
    pub input_enabled: bool,
    pub clipboard_enabled: bool,
    /// Host-only privacy screen; never set from a viewer request.
    #[serde(default)]
    pub privacy_screen: bool,
    #[serde(default)]
    pub privacy_block_input: bool,
    /// Opt-in: report this computer's adapter MACs so others can wake it.
    #[serde(default)]
    pub wake_on_lan: bool,
    /// Viewers may record this computer's screen (they always show a notice).
    #[serde(default = "default_true")]
    pub allow_recording: bool,
    /// Applications the remote person cannot see or use.
    #[serde(default)]
    pub blocked_apps: Vec<BlockedApp>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BlockedApp {
    /// macOS bundle identifier or Windows executable file name.
    pub id: String,
    /// Display name shown in Settings.
    pub name: String,
}

const fn default_true() -> bool {
    true
}

const fn default_direct_udp_port() -> u16 {
    50_000
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum MouseMode {
    Auto,
    Absolute,
    Relative,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InputPreferences {
    pub mouse_mode: MouseMode,
    pub polling_rate: u16,
    pub release_shortcut: String,
    pub gamepad_enabled: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Locale {
    Vi,
    En,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Preferences {
    pub schema_version: u8,
    pub server_url: String,
    #[serde(default)]
    pub custom_server: bool,
    pub network_mode: NetworkMode,
    pub stream: StreamPreferences,
    pub host: HostPreferences,
    pub input: InputPreferences,
    pub locale: Locale,
    pub start_minimized: bool,
    pub diagnostics_enabled: bool,
    pub pinned_device_ids: Vec<String>,
    #[serde(default)]
    pub trusted_device_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsExport {
    pub path: String,
}
