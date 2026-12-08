// Tauri extracts owned command arguments and state guards through its command
// macro. References here are not valid IPC command arguments even though the
// implementation itself only borrows them.
#![allow(
    clippy::needless_pass_by_value,
    clippy::unwrap_used,
    clippy::unnecessary_wraps,
    clippy::manual_let_else,
    clippy::single_match_else,
    clippy::too_many_lines,
    clippy::single_match,
    clippy::uninlined_format_args
)]

use std::net::{IpAddr, SocketAddr, ToSocketAddrs, UdpSocket};

use tauri::{AppHandle, Manager, State};
use url::{Host, Url};

use crate::{
    engine::{EngineManager, probe_sidecar},
    error::DesktopError,
    models::{
        Capability, DiagnosticsExport, EngineKind, EngineStatus, LaunchEngineRequest, Locale,
        PROTOCOL_VERSION, Preferences, RuntimeCapabilities, RuntimeStatus, SANSER_VERSION,
    },
    storage,
};

fn platform_label() -> String {
    format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
}

fn is_peer_route(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(address) => {
            !address.is_unspecified()
                && !address.is_loopback()
                && !address.is_multicast()
                && !address.is_link_local()
                && address.octets() != [255, 255, 255, 255]
        }
        IpAddr::V6(address) => {
            !(address.is_unspecified()
                || address.is_loopback()
                || address.is_multicast()
                || address.is_unicast_link_local()
                || address.is_unique_local()
                || (address.segments()[0] == 0x2001 && address.segments()[1] == 0x0db8))
        }
    }
}

fn validated_route_target(server_url: &str) -> Result<(String, u16), DesktopError> {
    let url = Url::parse(server_url.trim())
        .map_err(|_| DesktopError::InvalidRequest("server URL is invalid".into()))?;
    let host = url
        .host()
        .ok_or_else(|| DesktopError::InvalidRequest("server URL has no host".into()))?;
    let loopback = match host {
        Host::Ipv4(address) => address.is_loopback(),
        Host::Ipv6(address) => address.is_loopback(),
        Host::Domain(domain) => domain.eq_ignore_ascii_case("localhost"),
    };
    if url.scheme() != "https" && !(url.scheme() == "http" && loopback) {
        return Err(DesktopError::InvalidRequest(
            "server URL must use HTTPS, except for loopback development".into(),
        ));
    }
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(DesktopError::InvalidRequest(
            "server URL contains unsupported credentials or metadata".into(),
        ));
    }
    let port = url
        .port_or_known_default()
        .ok_or_else(|| DesktopError::InvalidRequest("server URL has no usable port".into()))?;
    Ok((
        url.host_str()
            .ok_or_else(|| DesktopError::InvalidRequest("server URL has no host".into()))?
            .to_owned(),
        port,
    ))
}

fn discover_local_route_address(server_url: &str) -> Result<Option<String>, DesktopError> {
    let (host, port) = validated_route_target(server_url)?;
    let targets = (host.as_str(), port)
        .to_socket_addrs()
        .map_or_else(|_| Vec::new(), Iterator::collect::<Vec<SocketAddr>>);
    for target in targets {
        let bind_address = if target.is_ipv4() {
            "0.0.0.0:0"
        } else {
            "[::]:0"
        };
        let Ok(socket) = UdpSocket::bind(bind_address) else {
            continue;
        };
        if socket.connect(target).is_err() {
            continue;
        }
        let Ok(local) = socket.local_addr() else {
            continue;
        };
        if is_peer_route(local.ip()) {
            return Ok(Some(local.ip().to_string()));
        }
    }
    Ok(None)
}

/// Release check only. When the app runs with `SANSER_STARTUP_CHECK` set to a
/// file path, the window reports whether start-up finished and the app quits,
/// so CI can launch the built app (2.3.44 built fine but could not start).
#[tauri::command]
pub fn report_startup(app: AppHandle, ok: bool, message: Option<String>) {
    let Some(path) = std::env::var_os("SANSER_STARTUP_CHECK") else {
        return;
    };
    let text = if ok {
        "ok\n".to_owned()
    } else {
        let detail: String = message.unwrap_or_default().chars().take(300).collect();
        format!("failed: {detail}\n")
    };
    let _ = std::fs::write(path, text);
    app.exit(i32::from(!ok));
}

#[tauri::command]
pub fn get_runtime_status(
    app: AppHandle,
    engines: State<'_, EngineManager>,
) -> Result<RuntimeStatus, DesktopError> {
    let host = engines.status(&app, EngineKind::Host)?;
    let client = engines.status(&app, EngineKind::Client)?;
    let local_server = engines.status(&app, EngineKind::LocalServer)?;
    let host_probe = probe_sidecar(&app, EngineKind::Host);
    let client_probe = probe_sidecar(&app, EngineKind::Client);

    let host_capability = if !cfg!(any(target_os = "windows", target_os = "macos")) {
        Capability::unavailable("Native hosting requires Windows or macOS")
    } else if host.installed && host_probe.compatible {
        Capability::available()
    } else if host.installed {
        Capability::unavailable(
            host_probe
                .reason
                .clone()
                .unwrap_or_else(|| "Host sidecar capability probe failed".into()),
        )
    } else {
        Capability::unavailable("Native host engine is not bundled")
    };
    let client_capability = if !cfg!(any(target_os = "windows", target_os = "macos")) {
        Capability::unavailable("Native viewing requires Windows or macOS")
    } else if client.installed && client_probe.compatible {
        Capability::available()
    } else if client.installed {
        Capability::unavailable(
            client_probe
                .reason
                .clone()
                .unwrap_or_else(|| "Client sidecar capability probe failed".into()),
        )
    } else {
        Capability::unavailable("Native client engine is not bundled")
    };
    let platform_probe = if cfg!(target_os = "windows") {
        &host_probe
    } else {
        &client_probe
    };

    Ok(RuntimeStatus {
        platform: platform_label(),
        version: SANSER_VERSION,
        protocol_version: PROTOCOL_VERSION,
        capabilities: RuntimeCapabilities {
            desktop_shell: Capability::available(),
            secure_storage: Capability::available(),
            host_engine: host_capability,
            client_engine: client_capability,
            local_server: Capability::unavailable(
                "Local database/server mode is disabled; desktop uses the deployed PostgreSQL/Neon API",
            ),
            local_discovery: Capability::planned(
                "Signed mDNS/UDP discovery backend is not installed",
            ),
            web_rtc: Capability::planned("libdatachannel transport is not linked yet"),
            native_direct: if platform_probe.compatible && platform_probe.native_direct {
                Capability::available()
            } else {
                Capability::unavailable(platform_probe.reason.clone().unwrap_or_else(|| {
                    "Authenticated native direct transport is not available".into()
                }))
            },
            native_snv2: if platform_probe.compatible && platform_probe.native_snv2 {
                Capability::available()
            } else {
                Capability::unavailable(
                    "Native sidecar uses the authenticated legacy wire; shared SNV2 migration is not verified",
                )
            },
            gamepad: Capability::planned("Native controller state transport is not linked yet"),
            clipboard: if host_probe.clipboard || client_probe.clipboard {
                Capability::available()
            } else {
                Capability::unavailable("Update the native engine to use manual text clipboard")
            },
            p2p_v2: Capability::available(),
            cross_platform_host: host_probe.compatible && host_probe.cross_platform,
            cross_platform_client: client_probe.compatible && client_probe.cross_platform,
            multi_viewer_host: host_probe.compatible && host_probe.multi_viewer_host,
            host_audio: host_probe.compatible && host_probe.snv2_audio,
            client_audio: client_probe.compatible && client_probe.snv2_audio,
            host_codecs: if host_probe.hevc {
                vec![
                    crate::models::VideoCodec::H264,
                    crate::models::VideoCodec::Hevc,
                ]
            } else {
                vec![crate::models::VideoCodec::H264]
            },
            client_codecs: if client_probe.hevc {
                vec![
                    crate::models::VideoCodec::H264,
                    crate::models::VideoCodec::Hevc,
                ]
            } else {
                vec![crate::models::VideoCodec::H264]
            },
        },
        engines: vec![host, client, local_server],
    })
}

#[tauri::command]
pub async fn load_preferences(app: AppHandle) -> Result<Option<Preferences>, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::load_preferences(&app))
        .await
        .map_err(|error| DesktopError::Storage(format!("preferences task failed: {error}")))?
}

#[tauri::command]
pub async fn save_preferences(
    app: AppHandle,
    preferences: Preferences,
) -> Result<(), DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::save_preferences(&app, &preferences))
        .await
        .map_err(|error| DesktopError::Storage(format!("preferences task failed: {error}")))?
}

/// Whether the blocked app list in the preferences file is the one the host
/// saved in Sanser (see `storage::blocked_apps_trusted`).
#[tauri::command]
pub async fn blocked_apps_trusted(ids: Vec<String>) -> Result<bool, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::blocked_apps_trusted(&ids))
        .await
        .map_err(|_| DesktopError::SecureStorage)?
}

/// Records the blocked app list the host just saved or confirmed in Sanser.
#[tauri::command]
pub async fn protect_blocked_apps(ids: Vec<String>) -> Result<(), DesktopError> {
    if ids.len() > 64 || !ids.iter().all(|id| crate::engine::valid_blocked_app_id(id)) {
        return Err(DesktopError::InvalidRequest(
            "a blocked app identifier is invalid".into(),
        ));
    }
    tauri::async_runtime::spawn_blocking(move || storage::protect_blocked_apps(&ids))
        .await
        .map_err(|_| DesktopError::SecureStorage)?
}

#[tauri::command]
pub async fn secure_get(key: String) -> Result<Option<String>, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::secure_get(&key))
        .await
        .map_err(|_| DesktopError::SecureStorage)?
}

#[tauri::command]
pub async fn secure_set(key: String, value: String) -> Result<(), DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::secure_set(&key, value))
        .await
        .map_err(|_| DesktopError::SecureStorage)?
}

#[tauri::command]
pub async fn secure_delete(key: String) -> Result<(), DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::secure_delete(&key))
        .await
        .map_err(|_| DesktopError::SecureStorage)?
}

/// Returns the local interface address selected by the OS for the configured
/// API route. UDP `connect` performs no network I/O, and loopback/link-local
/// addresses are never advertised to another device.
#[tauri::command]
pub async fn get_local_route_address(server_url: String) -> Result<Option<String>, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || discover_local_route_address(&server_url))
        .await
        .map_err(|error| DesktopError::Process(format!("route discovery task failed: {error}")))?
}

#[tauri::command]
pub async fn launch_engine(
    app: AppHandle,
    p2p: State<'_, P2pSessionManager>,
    relay: State<'_, crate::relay::RelayManager>,
    mut request: LaunchEngineRequest,
) -> Result<(), DesktopError> {
    if !crate::voice_window::native_replacement_allowed(&app, request.kind) {
        return Err(DesktopError::Unavailable(
            "Close enhanced voice before replacing a desktop session".into(),
        ));
    }
    let reserved_socket = if request.relay {
        relay.verify_launch(&request)?;
        request.relay_transport = relay.transport(
            request.kind,
            request.session_id.as_deref().unwrap_or_default(),
        );
        None
    } else {
        if let Some(id) = request
            .session_id
            .as_deref()
            .and_then(|id| uuid::Uuid::parse_str(id).ok())
        {
            relay.stop_peer(request.kind, id);
        } else {
            relay.stop_for_engine(request.kind);
        }
        p2p.take_selected_socket(&mut request)?
    };
    tauri::async_runtime::spawn_blocking(move || {
        request.panel_english = matches!(
            storage::load_preferences(&app),
            Ok(Some(Preferences {
                locale: Locale::En,
                ..
            }))
        );
        let result = app
            .state::<EngineManager>()
            .launch(&app, &request, reserved_socket);
        if result.is_err()
            && request.relay
            && let Some(id) = request
                .session_id
                .as_deref()
                .and_then(|id| uuid::Uuid::parse_str(id).ok())
        {
            app.state::<crate::relay::RelayManager>()
                .stop_peer(request.kind, id);
        }
        result
    })
    .await
    .map_err(|_| DesktopError::Process("native launch task failed".into()))?
}

#[tauri::command]
pub fn stop_engine(
    engines: State<'_, EngineManager>,
    relay: State<'_, crate::relay::RelayManager>,
    kind: EngineKind,
    session_id: Option<String>,
) -> Result<(), DesktopError> {
    if let Some(session) = session_id {
        let session = uuid::Uuid::parse_str(&session)
            .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
        let result = engines.stop_for_session(kind, session);
        relay.stop_peer(kind, session);
        result
    } else {
        let result = engines.stop(kind);
        relay.stop_for_engine(kind);
        result
    }
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn set_group_voice(
    engines: State<'_, EngineManager>,
    kind: EngineKind,
    sharing_id: String,
    session_id: Option<String>,
    joined: bool,
    microphone: bool,
    deafened: bool,
) -> Result<(), DesktopError> {
    let parse = |value: &str| {
        uuid::Uuid::parse_str(value).map_err(|_| {
            DesktopError::InvalidRequest("Group voice identifiers must be UUIDs".into())
        })
    };
    engines.set_group_voice(
        kind,
        parse(&sharing_id)?,
        session_id.as_deref().map(parse).transpose()?,
        joined,
        microphone,
        deafened,
    )
}

#[tauri::command]
pub fn get_group_voice_status(
    engines: State<'_, EngineManager>,
    kind: EngineKind,
    sharing_id: String,
    session_id: Option<String>,
) -> Result<crate::voice::VoiceStatus, DesktopError> {
    let parse = |value: &str| {
        uuid::Uuid::parse_str(value).map_err(|_| {
            DesktopError::InvalidRequest("Group voice identifiers must be UUIDs".into())
        })
    };
    engines.group_voice_status(
        kind,
        parse(&sharing_id)?,
        session_id.as_deref().map(parse).transpose()?,
    )
}

#[tauri::command]
pub fn set_viewer_audio(
    engines: State<'_, EngineManager>,
    session_id: String,
    muted: bool,
) -> Result<(), DesktopError> {
    let session = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    engines.set_viewer_audio(session, muted)
}

#[tauri::command]
pub fn session_user_capabilities(
    engines: State<'_, EngineManager>,
    session_id: String,
) -> Result<crate::engine_user::Capabilities, DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    engines.user_capabilities(id)
}
#[tauri::command]
pub fn session_displays(
    engines: State<'_, EngineManager>,
    session_id: String,
) -> Result<crate::engine_user::DisplayList, DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    engines.displays(id)
}
#[tauri::command]
pub fn select_session_display(
    engines: State<'_, EngineManager>,
    session_id: String,
    index: u8,
) -> Result<(), DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    engines.select_display(id, index)
}
#[tauri::command]
pub fn session_file_status(
    engines: State<'_, EngineManager>,
    kind: crate::models::EngineKind,
    session_id: String,
) -> Result<crate::file_transfer::Snapshot, DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    Ok(engines.file_service(kind, id)?.snapshot())
}
#[tauri::command]
pub async fn session_file_action(
    app: AppHandle,
    engines: State<'_, EngineManager>,
    kind: crate::models::EngineKind,
    session_id: String,
    action: crate::file_transfer::Action,
) -> Result<crate::file_transfer::Snapshot, DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    let files = engines.file_service(kind, id)?;
    let directory = if matches!(action, crate::file_transfer::Action::Accept { .. }) {
        Some(
            app.path()
                .download_dir()
                .map_err(|_| DesktopError::Storage("Downloads directory is unavailable".into()))?,
        )
    } else {
        None
    };
    tauri::async_runtime::spawn_blocking(move || {
        files.action(action, directory).map_err(DesktopError::from)
    })
    .await
    .map_err(|_| DesktopError::Process("File operation ended unexpectedly".into()))?
}
#[tauri::command]
pub async fn session_user_action(
    engines: State<'_, EngineManager>,
    session_id: String,
    operation: String,
    text: Option<String>,
) -> Result<String, DesktopError> {
    let id = uuid::Uuid::parse_str(&session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))?;
    let pending = engines.user_action(id, &operation, text.as_deref().unwrap_or(""))?;
    tauri::async_runtime::spawn_blocking(move || pending.wait())
        .await
        .map_err(|_| DesktopError::Process("Native text operation ended unexpectedly".into()))?
}

#[tauri::command]
pub async fn sharing_engine_add_peer(
    app: AppHandle,
    p2p: State<'_, P2pSessionManager>,
    relay: State<'_, crate::relay::RelayManager>,
    mut request: LaunchEngineRequest,
) -> Result<(), DesktopError> {
    // Sharing currently uses per-viewer Direct sockets. Never replace the
    // existing host/relay process to add one member.
    if request.sharing_id.is_none() {
        return Err(DesktopError::InvalidRequest(
            "a Direct sharing peer is required".into(),
        ));
    }
    let socket = if request.relay {
        relay.verify_launch(&request)?;
        None
    } else {
        p2p.take_selected_socket(&mut request)?
    };
    tauri::async_runtime::spawn_blocking(move || {
        app.state::<EngineManager>()
            .add_sharing_peer(&app, &request, socket)
    })
    .await
    .map_err(|_| DesktopError::Process("native sharing task failed".into()))?
}

#[tauri::command]
pub async fn sharing_engine_remove_peer(
    app: AppHandle,
    sharing_id: String,
    viewer_id: String,
) -> Result<(), DesktopError> {
    let parse = |value: &str| {
        uuid::Uuid::parse_str(value)
            .map_err(|_| DesktopError::InvalidRequest("sharing identifiers must be UUIDs".into()))
    };
    let group = parse(&sharing_id)?;
    let viewer = parse(&viewer_id)?;
    tauri::async_runtime::spawn_blocking(move || {
        app.state::<EngineManager>()
            .remove_sharing_peer(group, viewer)
    })
    .await
    .map_err(|_| DesktopError::Process("native sharing task failed".into()))?
}

#[tauri::command]
pub fn sharing_engine_peer_status(
    engines: State<'_, EngineManager>,
    sharing_id: String,
) -> Result<Vec<crate::models::SharingPeerStatus>, DesktopError> {
    let group = uuid::Uuid::parse_str(&sharing_id)
        .map_err(|_| DesktopError::InvalidRequest("sharing ID must be a UUID".into()))?;
    engines.sharing_peer_status(group)
}

#[tauri::command]
pub fn route_recovery_plan(request: sanser_p2p::RecoveryEvidence) -> sanser_p2p::RecoveryPlan {
    sanser_p2p::plan_route_recovery(&request)
}

#[tauri::command]
pub fn get_engine_status(
    app: AppHandle,
    engines: State<'_, EngineManager>,
    relay: State<'_, crate::relay::RelayManager>,
    kind: EngineKind,
) -> Result<EngineStatus, DesktopError> {
    let mut status = engines.status(&app, kind)?;
    // A transport reset can make native input time out before this 2s poll.
    // Do not lose the relay failure just because the sidecar already exited.
    if !status.user_closed
        && !engines.is_sharing(kind)
        && let Some(id) = status.session_id
        && let Some(failure) = relay.take_peer_failure(kind, id)
    {
        let recoverable = !matches!(
            status.startup_failure,
            Some(
                crate::models::NativeStartupFailure::AuthRejected
                    | crate::models::NativeStartupFailure::DecodeFailed
            )
        );
        if recoverable {
            engines.record_relay_failure(kind, id, &failure);
        }
        let _ = engines.stop_for_session(kind, id);
        status.running = false;
        status.process_id = None;
        status.last_error = Some(failure);
        if recoverable {
            status.route_failure = status
                .last_error
                .as_deref()
                .and_then(crate::engine_output::relay_route_failure);
        }
    }
    Ok(status)
}

const RECORDING_MAX_BYTES: u64 = 3_800_000_000;
const RECORDING_MAX_SECONDS: u64 = 2 * 3600;

fn recordings_folder(app: &AppHandle) -> Result<std::path::PathBuf, DesktopError> {
    Ok(app
        .path()
        .download_dir()
        .map_err(|_| DesktopError::Storage("Downloads directory is unavailable".into()))?
        .join("Sanser")
        .join("Recordings"))
}

fn parse_session(session_id: &str) -> Result<uuid::Uuid, DesktopError> {
    uuid::Uuid::parse_str(session_id)
        .map_err(|_| DesktopError::InvalidRequest("sessionId must be a UUID".into()))
}

#[tauri::command]
pub fn start_session_recording(
    app: AppHandle,
    engines: State<'_, EngineManager>,
    session_id: String,
) -> Result<crate::engine_user::RecordingStatus, DesktopError> {
    let id = parse_session(&session_id)?;
    let current = engines.recording_status(id)?;
    if !current.capable {
        return Err(DesktopError::Unavailable(
            "Recording is unavailable for this connection (an SNV2 H.264 session is required)"
                .into(),
        ));
    }
    if matches!(current.state, "waiting" | "recording") {
        return Ok(current);
    }
    let folder = recordings_folder(&app)?;
    std::fs::create_dir_all(&folder)?;
    let stem = format!(
        "sanser-recording-{}Z",
        crate::problem_report::utc_stamp(crate::problem_report::epoch_seconds())
    );
    let path = crate::problem_report::unique_path(&folder, &stem, "mp4");
    let path = path
        .to_str()
        .ok_or_else(|| DesktopError::Storage("Recording path is not valid UTF-8".into()))?
        .to_owned();
    engines.recording_command(
        id,
        Some((&path, RECORDING_MAX_BYTES, RECORDING_MAX_SECONDS)),
    )
}

#[tauri::command]
pub fn stop_session_recording(
    engines: State<'_, EngineManager>,
    session_id: String,
) -> Result<crate::engine_user::RecordingStatus, DesktopError> {
    engines.recording_command(parse_session(&session_id)?, None)
}

#[tauri::command]
pub fn session_recording_status(
    engines: State<'_, EngineManager>,
    session_id: String,
) -> Result<crate::engine_user::RecordingStatus, DesktopError> {
    engines.recording_status(parse_session(&session_id)?)
}

#[tauri::command]
pub fn open_recordings_folder(app: AppHandle) -> Result<(), DesktopError> {
    let folder = recordings_folder(&app)?;
    std::fs::create_dir_all(&folder)?;
    crate::problem_report::open_folder(&folder);
    Ok(())
}

#[tauri::command]
pub async fn create_problem_report(
    app: AppHandle,
    diagnostics: String,
    capabilities: String,
) -> Result<crate::problem_report::ProblemReport, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || {
        crate::problem_report::create(&app, &diagnostics, &capabilities)
    })
    .await
    .map_err(|error| DesktopError::Storage(format!("report task failed: {error}")))?
}

#[tauri::command]
pub fn open_problem_report_folder(app: AppHandle) -> Result<(), DesktopError> {
    let folder = app
        .path()
        .download_dir()
        .map_err(|_| DesktopError::Storage("Downloads directory is unavailable".into()))?
        .join("Sanser")
        .join("Reports");
    std::fs::create_dir_all(&folder)?;
    crate::problem_report::open_folder(&folder);
    Ok(())
}

#[tauri::command]
pub fn open_github_issue(url: String) -> Result<(), DesktopError> {
    crate::problem_report::open_issue(&url)
}

#[tauri::command]
pub async fn export_diagnostics(
    app: AppHandle,
    contents: String,
) -> Result<DiagnosticsExport, DesktopError> {
    tauri::async_runtime::spawn_blocking(move || storage::export_diagnostics(&app, &contents))
        .await
        .map_err(|error| DesktopError::Storage(format!("diagnostics task failed: {error}")))?
}

use sanser_p2p::{
    CandidatePair, GathererConfig, P2pCandidate, PairState, check_connectivity_measured,
    gather_candidates_on_socket, make_pair_id, pair_priority,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use socket2::{Domain, Protocol, Socket, Type};
use std::time::Duration;
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};
use tokio::sync::mpsc;
use zeroize::Zeroize;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum P2pTransportPhase {
    Gathering,
    Gathered,
    Selected,
}

struct P2pTransport {
    session_id: uuid::Uuid,
    attempt_id: uuid::Uuid,
    sockets: Vec<P2pTransportSocket>,
    selected_socket: Option<usize>,
    selected_probe: Option<sanser_p2p::ProbeStatistics>,
    monitor: Option<sanser_p2p::standby::Config>,
    phase: P2pTransportPhase,
}

struct P2pTransportSocket {
    socket: Arc<tokio::net::UdpSocket>,
    candidates: Vec<P2pCandidate>,
}

#[derive(Default)]
pub struct P2pSessionManager {
    transport: Mutex<std::collections::HashMap<uuid::Uuid, P2pTransport>>,
}

impl P2pSessionManager {
    fn lock_transport(
        &self,
    ) -> Result<
        std::sync::MutexGuard<'_, std::collections::HashMap<uuid::Uuid, P2pTransport>>,
        String,
    > {
        self.transport
            .lock()
            .map_err(|_| "P2P transport state is unavailable".to_owned())
    }

    fn clear_if_current(&self, session_id: uuid::Uuid, attempt_id: uuid::Uuid) {
        if let Ok(mut transport) = self.transport.lock()
            && transport.get(&session_id).is_some_and(|current| {
                current.session_id == session_id && current.attempt_id == attempt_id
            })
        {
            transport.remove(&session_id);
        }
    }

    fn take_selected_socket(
        &self,
        request: &mut LaunchEngineRequest,
    ) -> Result<Option<crate::direct::DirectTransport>, DesktopError> {
        let Some(session_id) = request.session_id.as_deref() else {
            return Ok(None);
        };
        let session_id = uuid::Uuid::parse_str(session_id)
            .map_err(|_| DesktopError::InvalidRequest("engine sessionId must be a UUID".into()))?;
        let mut transport = self
            .transport
            .lock()
            .map_err(|_| DesktopError::Process("P2P transport state is unavailable".into()))?;
        let Some(current) = transport.get(&session_id) else {
            if request.udp_connect.is_some() || request.udp_bind_port.is_some() {
                return Err(DesktopError::Process(
                    "the selected P2P socket is no longer reserved".into(),
                ));
            }
            return Ok(None);
        };
        if current.session_id != session_id {
            return Err(DesktopError::Process(
                "selected P2P socket belongs to another session".into(),
            ));
        }
        if current.phase != P2pTransportPhase::Selected {
            return Err(DesktopError::Process(
                "P2P connectivity has not selected a route".into(),
            ));
        }
        let selected_socket = current
            .selected_socket
            .and_then(|index| current.sockets.get(index))
            .ok_or_else(|| DesktopError::Process("selected P2P socket is unavailable".into()))?;
        let reserved_port = selected_socket
            .socket
            .local_addr()
            .map_err(|error| DesktopError::Process(error.to_string()))?
            .port();
        let requested_port = match request.kind {
            EngineKind::Host => request.udp_bind_port,
            EngineKind::Client => request.port,
            EngineKind::LocalServer => None,
        };
        if requested_port != Some(reserved_port) {
            return Err(DesktopError::InvalidRequest(
                "native engine port does not match the selected P2P socket".into(),
            ));
        }
        request.direct_probe.clone_from(&current.selected_probe);
        request.direct_attempt_id = Some(current.attempt_id.to_string());
        Ok(transport.remove(&session_id).and_then(|mut selected| {
            let index = selected.selected_socket?;
            (index < selected.sockets.len()).then(|| crate::direct::DirectTransport {
                socket: selected.sockets.swap_remove(index).socket,
                monitor: selected.monitor.take(),
            })
        }))
    }
}

#[tauri::command]
pub fn p2p_stop(manager: State<'_, P2pSessionManager>, attempt_id: String) -> Result<(), String> {
    let attempt_id = uuid::Uuid::parse_str(attempt_id.trim())
        .map_err(|_| "P2P attemptId must be a UUID".to_owned())?;
    let mut current = manager.lock_transport()?;
    current.retain(|_, transport| transport.attempt_id != attempt_id);
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pGatherResult {
    pub candidates: Vec<P2pCandidate>,
    pub local_port: u16,
    pub stun_succeeded: bool,
    pub port_mapping_succeeded: bool,
    pub ipv6_available: bool,
    pub public_endpoint: Option<String>,
    pub duration_ms: u64,
}

#[tauri::command]
pub async fn p2p_gather(
    manager: State<'_, P2pSessionManager>,
    session_id: String,
    attempt_id: String,
    stun_servers: Vec<String>,
    preferred_local_port: Option<u16>,
) -> Result<P2pGatherResult, String> {
    let session_id = uuid::Uuid::parse_str(session_id.trim())
        .map_err(|_| "P2P sessionId must be a UUID".to_owned())?;
    let attempt_id = uuid::Uuid::parse_str(attempt_id.trim())
        .map_err(|_| "P2P attemptId must be a UUID".to_owned())?;
    if stun_servers.len() > 3 {
        return Err("At most three STUN servers may be used per attempt".into());
    }
    let stun_servers = stun_servers
        .iter()
        .map(|server| validate_stun_server(server))
        .collect::<Result<Vec<_>, _>>()?;
    if preferred_local_port.is_some_and(|port| port < 1_024) {
        return Err("Preferred host UDP port must be between 1024 and 65535".into());
    }
    let bind_port = preferred_local_port.unwrap_or(0);
    let ipv4_socket = Arc::new(
        tokio::net::UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, bind_port))
            .await
            .map_err(|error| {
                if preferred_local_port.is_some() {
                    format!("Unable to reserve fixed host UDP port {bind_port}: {error}")
                } else {
                    format!("Unable to reserve the P2P UDP socket: {error}")
                }
            })?,
    );
    let local_port = ipv4_socket
        .local_addr()
        .map_err(|error| error.to_string())?
        .port();
    let ipv6_socket = bind_ipv6_socket(local_port).ok().map(Arc::new);
    {
        let mut current = manager.lock_transport()?;
        let mut sockets = vec![P2pTransportSocket {
            socket: Arc::clone(&ipv4_socket),
            candidates: Vec::new(),
        }];
        if let Some(socket) = &ipv6_socket {
            sockets.push(P2pTransportSocket {
                socket: Arc::clone(socket),
                candidates: Vec::new(),
            });
        }
        if !current.contains_key(&session_id) && current.len() >= 4 {
            return Err("At most four P2P negotiations may run concurrently".into());
        }
        current.insert(
            session_id,
            P2pTransport {
                session_id,
                attempt_id,
                sockets,
                selected_socket: None,
                selected_probe: None,
                monitor: None,
                phase: P2pTransportPhase::Gathering,
            },
        );
    }
    let ipv4_config = GathererConfig {
        stun_servers,
        total_timeout: Duration::from_secs(3),
        port_mapping_enabled: true,
        ipv6_enabled: false,
        generation: 1,
    };

    // Drain incremental events so a machine with many interfaces cannot block
    // gathering on a full diagnostics channel.
    let (tx, mut rx) = mpsc::channel(128);
    let drain = tokio::spawn(async move { while rx.recv().await.is_some() {} });
    let ipv4_tx = tx.clone();
    let ipv6_tx = tx.clone();
    drop(tx);
    let ipv4_gather = gather_candidates_on_socket(ipv4_config.clone(), &ipv4_socket, ipv4_tx);
    let ipv6_gather = async move {
        let socket = ipv6_socket.as_ref()?;
        let mut config = ipv4_config;
        config.port_mapping_enabled = false;
        config.ipv6_enabled = true;
        gather_candidates_on_socket(config, socket, ipv6_tx)
            .await
            .ok()
    };
    let (gather_result, ipv6_result) = tokio::join!(ipv4_gather, ipv6_gather);
    let _ = drain.await;
    let mut gather_result = match gather_result {
        Ok(result) => result,
        Err(error) => {
            manager.clear_if_current(session_id, attempt_id);
            return Err(error.to_string());
        }
    };
    if let Some(manual_port) = preferred_local_port
        && let Some(public_address) = gather_result
            .candidates
            .iter()
            .find(|candidate| {
                matches!(
                    candidate.candidate_type,
                    sanser_p2p::CandidateType::ServerReflexive
                        | sanser_p2p::CandidateType::PortMapped
                )
            })
            .map(|candidate| candidate.address)
        && let Some(candidate) = manual_forward_candidate(public_address, manual_port)
        && !gather_result
            .candidates
            .iter()
            .any(|existing| existing.endpoint() == candidate.endpoint())
    {
        // A symmetric NAT may give STUN a random source port even when the
        // router has an explicit public:fixed -> host:fixed rule. Advertise
        // that fixed endpoint as a lower-priority fallback.
        gather_result.candidates.push(candidate);
    }
    let mut candidates = gather_result.candidates.clone();
    if let Some(result) = &ipv6_result {
        candidates.extend(result.candidates.iter().cloned());
    }
    // Native media is IPv4-only today. Do not advertise unusable IPv6 paths
    // or let their higher priority evict IPv4 LAN/STUN/router candidates.
    candidates.retain(|candidate| candidate.address.is_ipv4());
    let candidates = sanser_p2p::select_signaling_candidates(candidates);
    let signaled_ids = candidates
        .iter()
        .map(|candidate| candidate.id.clone())
        .collect::<HashSet<_>>();
    {
        let mut current = manager.lock_transport()?;
        let Some(transport) = current.get_mut(&session_id).filter(|transport| {
            transport.session_id == session_id && transport.attempt_id == attempt_id
        }) else {
            return Err("P2P gathering was superseded by another attempt".into());
        };
        transport.sockets[0].candidates = gather_result
            .candidates
            .iter()
            .filter(|candidate| signaled_ids.contains(&candidate.id))
            .cloned()
            .collect();
        if let Some(ipv6_result) = &ipv6_result
            && let Some(socket) = transport.sockets.get_mut(1)
        {
            socket.candidates = ipv6_result
                .candidates
                .iter()
                .filter(|candidate| signaled_ids.contains(&candidate.id))
                .cloned()
                .collect();
        }
        transport.phase = P2pTransportPhase::Gathered;
        // Keep the bounded signaling set for the command result below.
        gather_result.candidates = candidates;
    }

    let public_endpoint = gather_result
        .candidates
        .iter()
        .find(|candidate| {
            matches!(
                candidate.candidate_type,
                sanser_p2p::CandidateType::PortMapped | sanser_p2p::CandidateType::ServerReflexive
            )
        })
        .map(|candidate| candidate.endpoint().to_string());
    let ipv6_available = ipv6_result
        .as_ref()
        .is_some_and(|result| !result.candidates.is_empty());
    let duration_ms = ipv6_result
        .as_ref()
        .map_or(gather_result.duration_ms, |result| {
            result.duration_ms.max(gather_result.duration_ms)
        });
    Ok(P2pGatherResult {
        candidates: gather_result.candidates,
        local_port,
        stun_succeeded: gather_result.stun_succeeded,
        port_mapping_succeeded: gather_result.port_mapping_succeeded,
        ipv6_available,
        public_endpoint,
        duration_ms,
    })
}

fn bind_ipv6_socket(port: u16) -> std::io::Result<tokio::net::UdpSocket> {
    let socket = Socket::new(Domain::IPV6, Type::DGRAM, Some(Protocol::UDP))?;
    socket.set_only_v6(true)?;
    socket.set_nonblocking(true)?;
    socket.bind(&SocketAddr::new(std::net::Ipv6Addr::UNSPECIFIED.into(), port).into())?;
    tokio::net::UdpSocket::from_std(socket.into())
}

fn manual_forward_candidate(address: IpAddr, port: u16) -> Option<P2pCandidate> {
    let candidate_type = sanser_p2p::CandidateType::Manual;
    let mapping_protocol = sanser_p2p::MappingProtocol::Manual;
    let clean_address = address.to_string().replace(['.', ':'], "-");
    let candidate = P2pCandidate {
        id: format!("manual-{clean_address}-{port}"),
        candidate_type,
        address,
        port,
        protocol: sanser_p2p::TransportProtocol::Udp,
        interface_index: None,
        mapping_protocol,
        priority: sanser_p2p::candidate_priority(candidate_type, mapping_protocol, u16::MAX)
            .ok()?,
        foundation: format!("manual-{clean_address}"),
    };
    candidate.validate().is_ok().then_some(candidate)
}

fn validate_stun_server(value: &str) -> Result<String, String> {
    let value = value.trim();
    let endpoint = value.strip_prefix("stun:").unwrap_or(value);
    if value.len() > 255
        || endpoint.is_empty()
        || endpoint
            .bytes()
            .any(|byte| byte.is_ascii_whitespace() || matches!(byte, b'/' | b'?' | b'#' | b'@'))
    {
        return Err("STUN server must be a host and optional port".into());
    }
    Ok(format!("stun:{endpoint}"))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct P2pPunchRequest {
    pub session_id: String,
    pub attempt_id: String,
    pub remote_candidates: Vec<P2pCandidate>,
    pub controlling: bool,
    pub local_device_id: String,
    pub peer_device_id: String,
    pub session_credential: String,
}

impl Drop for P2pPunchRequest {
    fn drop(&mut self) {
        self.session_credential.zeroize();
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pPunchResult {
    pub local_port: u16,
    pub remote_address: String,
    pub remote_port: u16,
    pub selection: DirectSelectionDiagnostics,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectSelectionDiagnostics {
    pub pair_id: String,
    pub local_candidate_type: sanser_p2p::CandidateType,
    pub local_candidate_endpoint: String,
    pub local_candidate_interface: Option<sanser_p2p::NetworkInterface>,
    pub local_mapping_protocol: sanser_p2p::MappingProtocol,
    pub probe_source_endpoint: Option<String>,
    pub probe_source_interface: Option<sanser_p2p::NetworkInterface>,
    pub remote_candidate_type: sanser_p2p::CandidateType,
    pub remote_mapping_protocol: sanser_p2p::MappingProtocol,
    pub remote_candidate_endpoint: String,
    pub verified_remote_endpoint: String,
    pub probe: Option<sanser_p2p::ProbeStatistics>,
    pub reason: String,
}

#[tauri::command]
pub async fn p2p_punch(
    manager: State<'_, P2pSessionManager>,
    mut request: P2pPunchRequest,
) -> Result<P2pPunchResult, String> {
    let session_id = uuid::Uuid::parse_str(request.session_id.trim())
        .map_err(|_| "P2P sessionId must be a UUID".to_owned())?;
    let attempt_id = uuid::Uuid::parse_str(request.attempt_id.trim())
        .map_err(|_| "P2P attemptId must be a UUID".to_owned())?;
    let local_device_id = uuid::Uuid::parse_str(request.local_device_id.trim())
        .map_err(|_| "localDeviceId must be a UUID".to_owned())?;
    let peer_device_id = uuid::Uuid::parse_str(request.peer_device_id.trim())
        .map_err(|_| "peerDeviceId must be a UUID".to_owned())?;
    if local_device_id == peer_device_id {
        return Err("P2P peers must be different devices".into());
    }
    if !(32..=256).contains(&request.session_credential.len())
        || !request.session_credential.is_ascii()
    {
        return Err("P2P session credential is invalid".into());
    }
    if request.remote_candidates.is_empty() || request.remote_candidates.len() > 64 {
        return Err("Remote candidate count must be between 1 and 64".into());
    }
    for candidate in &request.remote_candidates {
        candidate
            .validate()
            .map_err(|_| "Remote candidate metadata is invalid".to_owned())?;
    }

    let sockets = {
        let current = manager.lock_transport()?;
        let transport = current
            .get(&session_id)
            .filter(|transport| {
                transport.session_id == session_id && transport.attempt_id == attempt_id
            })
            .ok_or_else(|| "No gathered P2P socket exists for this session".to_owned())?;
        if transport.phase != P2pTransportPhase::Gathered {
            return Err("P2P socket is not ready for connectivity checks".into());
        }
        transport
            .sockets
            .iter()
            .enumerate()
            .map(|(index, entry)| (index, Arc::clone(&entry.socket), entry.candidates.clone()))
            .collect::<Vec<_>>()
    };
    // Both native media engines currently bind IPv4 sockets. Selecting an IPv6
    // probe would succeed here and fail at launch, preventing IPv4 fallback.
    let sockets = sockets
        .into_iter()
        .filter(|(_, socket, _)| socket.local_addr().is_ok_and(|address| address.is_ipv4()));

    let probe_key = derive_probe_key(session_id, &request.session_credential);
    request.session_credential.zeroize();
    let mut selected_route = None;
    let mut last_error = None;
    for (index, socket, local_candidates) in sockets {
        let mut pairs = build_candidate_pairs(
            &local_candidates,
            &request.remote_candidates,
            request.controlling,
        );
        if pairs.is_empty() {
            continue;
        }
        match check_connectivity_measured(
            &socket,
            &mut pairs,
            session_id,
            device_hash(local_device_id),
            device_hash(peer_device_id),
            &probe_key,
            request.controlling,
            Duration::from_secs(6),
        )
        .await
        {
            Ok(selection) => {
                let pair = &selection.pair;
                let local = local_candidates
                    .iter()
                    .find(|candidate| candidate.id == pair.local_candidate_id)
                    .ok_or_else(|| "Selected local candidate metadata is missing".to_owned())?;
                let remote = request
                    .remote_candidates
                    .iter()
                    .find(|candidate| candidate.id == pair.remote_candidate_id)
                    .ok_or_else(|| "Selected remote candidate metadata is missing".to_owned())?;
                let details = DirectSelectionDiagnostics {
                    pair_id: pair.pair_id.clone(),
                    local_candidate_type: local.candidate_type,
                    local_candidate_endpoint: local.endpoint().to_string(),
                    // Advertised candidate metadata only. A wildcard UDP socket
                    // does not bind the selected candidate to this physical NIC.
                    local_candidate_interface: sanser_p2p::enumerate_interfaces()
                        .unwrap_or_default()
                        .into_iter()
                        .find(|iface| {
                            Some(iface.index) == local.interface_index
                                && iface.address == local.address
                        }),
                    local_mapping_protocol: local.mapping_protocol,
                    probe_source_endpoint: None,
                    probe_source_interface: None,
                    remote_candidate_type: remote.candidate_type,
                    remote_mapping_protocol: remote.mapping_protocol,
                    remote_candidate_endpoint: remote.endpoint().to_string(),
                    verified_remote_endpoint: pair.remote.to_string(),
                    probe: selection.probe.clone(),
                    reason: selection.reason.to_owned(),
                };
                selected_route = Some((index, socket, selection.pair, details));
                break;
            }
            Err(error) => last_error = Some(error.to_string()),
        }
    }
    let Some((selected_index, socket, selected, mut details)) = selected_route else {
        manager.clear_if_current(session_id, attempt_id);
        return Err(last_error.unwrap_or_else(|| {
            "No compatible IPv4 media candidate pair could be constructed".into()
        }));
    };
    // Discover the OS route without connecting the reserved media socket:
    // standby paths must continue receiving on this original NAT binding.
    if let Ok(discovery) = tokio::net::UdpSocket::bind("0.0.0.0:0").await
        && discovery.connect(selected.remote).await.is_ok()
        && let Ok(source) = discovery.local_addr()
    {
        // This endpoint belongs to the separate route-lookup socket. Do not
        // fabricate a source IP/port for the unconnected media socket.
        details.probe_source_endpoint = Some(source.to_string());
        details.probe_source_interface = sanser_p2p::enumerate_interfaces()
            .unwrap_or_default()
            .into_iter()
            .find(|interface| interface.address == source.ip());
    }
    {
        let mut current = manager.lock_transport()?;
        let Some(transport) = current.get_mut(&session_id).filter(|transport| {
            transport.session_id == session_id && transport.attempt_id == attempt_id
        }) else {
            return Err("P2P connectivity check was superseded".into());
        };
        transport.monitor = Some(sanser_p2p::standby::Config {
            session: session_id,
            local_device: device_hash(local_device_id),
            peer_device: device_hash(peer_device_id),
            key: probe_key,
            controlling: request.controlling,
            active: selected.remote,
            alternatives: request
                .remote_candidates
                .iter()
                .filter(|candidate| candidate.address.is_ipv4())
                .map(P2pCandidate::endpoint)
                .collect(),
        });
        transport.selected_socket = Some(selected_index);
        transport.selected_probe.clone_from(&details.probe);
        transport.phase = P2pTransportPhase::Selected;
    }
    let local_port = socket
        .local_addr()
        .map_err(|error| error.to_string())?
        .port();
    Ok(P2pPunchResult {
        local_port,
        remote_address: selected.remote.ip().to_string(),
        remote_port: selected.remote.port(),
        selection: details,
    })
}

fn build_candidate_pairs(
    local_candidates: &[P2pCandidate],
    remote_candidates: &[P2pCandidate],
    controlling: bool,
) -> Vec<CandidatePair> {
    let mut seen = HashSet::new();
    let mut pairs = Vec::new();
    for local in local_candidates {
        for remote in remote_candidates
            .iter()
            .filter(|candidate| candidate.address.is_ipv4() == local.address.is_ipv4())
        {
            let pair_id = make_pair_id(&local.id, &remote.id);
            if !seen.insert(pair_id.clone()) {
                continue;
            }
            let priority = if controlling {
                pair_priority(local.priority, remote.priority)
            } else {
                pair_priority(remote.priority, local.priority)
            };
            pairs.push(CandidatePair {
                pair_id,
                local: local.endpoint(),
                remote: remote.endpoint(),
                local_candidate_id: local.id.clone(),
                remote_candidate_id: remote.id.clone(),
                priority,
                state: PairState::Waiting,
            });
        }
    }
    pairs
}

fn derive_probe_key(session_id: uuid::Uuid, credential: &str) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(b"sanser-p2p-connectivity-probe-v1\0");
    hasher.update(session_id.as_bytes());
    hasher.update(credential.as_bytes());
    hasher.finalize().into()
}

fn device_hash(device_id: uuid::Uuid) -> u64 {
    let mut hasher = Sha256::new();
    hasher.update(b"sanser-p2p-device-id-v1\0");
    hasher.update(device_id.as_bytes());
    let digest = hasher.finalize();
    u64::from_be_bytes(digest[..8].try_into().unwrap_or([0; 8]))
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;

    fn test_candidate(id: &str, address: &str, port: u16, preference: u16) -> P2pCandidate {
        let candidate_type = sanser_p2p::CandidateType::Host;
        let mapping = sanser_p2p::MappingProtocol::None;
        P2pCandidate {
            id: id.into(),
            candidate_type,
            address: address.parse().unwrap(),
            port,
            protocol: sanser_p2p::TransportProtocol::Udp,
            interface_index: Some(1),
            mapping_protocol: mapping,
            priority: sanser_p2p::candidate_priority(candidate_type, mapping, preference).unwrap(),
            foundation: format!("foundation-{id}"),
        }
    }

    #[test]
    fn peer_routes_exclude_addresses_that_cannot_identify_a_lan_peer() {
        assert!(!is_peer_route(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)));
        assert!(!is_peer_route(IpAddr::V4(std::net::Ipv4Addr::new(
            169, 254, 1, 2
        ))));
        assert!(is_peer_route(IpAddr::V4(std::net::Ipv4Addr::new(
            192, 168, 1, 10
        ))));
        assert!(!is_peer_route(IpAddr::V6(
            "fd12::10"
                .parse()
                .unwrap_or(std::net::Ipv6Addr::UNSPECIFIED)
        )));
        assert!(is_peer_route(IpAddr::V6(
            "2606:4700:4700::1111"
                .parse()
                .unwrap_or(std::net::Ipv6Addr::UNSPECIFIED)
        )));
    }

    #[test]
    fn route_discovery_accepts_https_and_rejects_insecure_remote_urls() {
        assert!(validated_route_target("https://sanser.example/api").is_ok());
        assert!(validated_route_target("http://127.0.0.1:5174").is_ok());
        assert!(validated_route_target("http://sanser.example").is_err());
        assert!(validated_route_target("file:///tmp/server").is_err());
    }

    #[test]
    fn candidate_pairs_match_on_controlling_and_controlled_peers() {
        let left = test_candidate("left", "192.168.1.10", 40_000, 60_000);
        let right = test_candidate("right", "192.168.1.20", 41_000, 50_000);
        let controlling = build_candidate_pairs(
            std::slice::from_ref(&left),
            std::slice::from_ref(&right),
            true,
        );
        let controlled = build_candidate_pairs(&[right], &[left], false);

        assert_eq!(controlling.len(), 1);
        assert_eq!(controlled.len(), 1);
        assert_eq!(controlling[0].pair_id, controlled[0].pair_id);
        assert_eq!(controlling[0].priority, controlled[0].priority);
    }

    #[test]
    fn candidate_pairs_support_ipv6_without_crossing_address_families() {
        let v6_left = test_candidate("v6-left", "2001:4860:4860::8888", 40_000, 60_000);
        let v6_right = test_candidate("v6-right", "2606:4700:4700::1111", 41_000, 50_000);
        let v4 = test_candidate("v4", "192.168.1.20", 41_000, 50_000);
        let pairs = build_candidate_pairs(&[v6_left], &[v4, v6_right], true);
        assert_eq!(pairs.len(), 1);
        assert!(pairs[0].local.is_ipv6());
        assert!(pairs[0].remote.is_ipv6());
    }

    #[test]
    fn probe_keys_are_bound_to_session_and_credential() {
        let first = uuid::Uuid::new_v4();
        let second = uuid::Uuid::new_v4();
        assert_eq!(
            derive_probe_key(first, "credential"),
            derive_probe_key(first, "credential")
        );
        assert_ne!(
            derive_probe_key(first, "credential"),
            derive_probe_key(second, "credential")
        );
        assert_ne!(
            derive_probe_key(first, "credential"),
            derive_probe_key(first, "other")
        );
    }

    #[test]
    fn stun_endpoint_validation_rejects_url_metadata() {
        assert_eq!(
            validate_stun_server("stun:stun.example.com:3478"),
            Ok("stun:stun.example.com:3478".into())
        );
        assert!(validate_stun_server("stun:user@127.0.0.1:3478").is_err());
        assert!(validate_stun_server("stun:example.test/path").is_err());
    }

    #[test]
    fn manual_forward_candidate_keeps_the_configured_udp_port() {
        let candidate =
            manual_forward_candidate(IpAddr::V4(std::net::Ipv4Addr::new(8, 8, 8, 8)), 50_000)
                .expect("public manual endpoint should validate");
        assert_eq!(candidate.port, 50_000);
        assert_eq!(candidate.candidate_type, sanser_p2p::CandidateType::Manual);
        assert_eq!(
            candidate.mapping_protocol,
            sanser_p2p::MappingProtocol::Manual
        );
    }

    #[tokio::test]
    async fn releasing_one_viewer_socket_keeps_the_other_reservation() {
        let manager = P2pSessionManager::default();
        let a = uuid::Uuid::new_v4();
        let b = uuid::Uuid::new_v4();
        let attempt = uuid::Uuid::new_v4();
        let socket = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let port = socket.local_addr().unwrap().port();
        for session in [a, b] {
            manager.lock_transport().unwrap().insert(
                session,
                P2pTransport {
                    session_id: session,
                    attempt_id: attempt,
                    sockets: vec![P2pTransportSocket {
                        socket: Arc::clone(&socket),
                        candidates: vec![],
                    }],
                    selected_socket: Some(0),
                    selected_probe: None,
                    monitor: None,
                    phase: P2pTransportPhase::Selected,
                },
            );
        }
        manager.clear_if_current(a, uuid::Uuid::new_v4());
        assert_eq!(manager.lock_transport().unwrap().len(), 2);
        manager.clear_if_current(a, attempt);
        assert!(manager.lock_transport().unwrap().contains_key(&b));
        let mut request:LaunchEngineRequest=serde_json::from_value(serde_json::json!({ "kind":"host","sessionId":b,"codec":"h264","fps":60,"bitrateKbps":25000,"width":1920,"height":1080,"networkMode":"direct","udpBindPort":port })).unwrap();
        assert!(
            manager
                .take_selected_socket(&mut request)
                .unwrap()
                .is_some()
        );
        assert!(manager.lock_transport().unwrap().is_empty());
    }
}
