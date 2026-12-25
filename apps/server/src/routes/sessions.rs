use axum::{
    Json,
    body::Bytes,
    extract::{Path, Query, State},
    http::{StatusCode, header},
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, Mac};
use sanser_core::NetworkMode;
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AuthContext, SessionAuth, audit},
    error::{ApiJson, AppError},
    events,
    models::{ConnectionSession, Device, Page, SessionAccess},
    routes::devices,
    state::AppState,
    time::now_unix,
};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CreateSessionRequest {
    #[serde(default)]
    access_mode: SessionAccess,
    #[serde(default)]
    requester_device_id: Option<String>,
    host_device_id: String,
    #[serde(default)]
    network_mode: NetworkMode,
    #[serde(default = "default_quality")]
    quality_profile: String,
    #[serde(default = "default_codec")]
    requested_codec: String,
    /// Sent with the Custom profile so the host uses the requester's values.
    #[serde(default)]
    requested_stream: Option<crate::models::RequestedStream>,
    /// Ultra low latency pacing, for any profile.
    #[serde(default)]
    ultra_low_latency: bool,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AcceptSessionRequest {
    /// The host saw that the requester is a guest and accepted on purpose.
    #[serde(default)]
    guest_confirmed: bool,
    /// Guests default to view-only; the host may grant control here.
    #[serde(default)]
    access_mode: Option<SessionAccess>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NativeCredentialsQuery {
    device_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NativeReadyRequest {
    device_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NativeStartedRequest {
    device_id: String,
    requester_ready_at: i64,
}

pub async fn native_started(
    State(state): State<AppState>,
    // Friends watching a sharing group report through their scoped token.
    SessionAuth(auth): SessionAuth,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<NativeStartedRequest>,
) -> Result<StatusCode, AppError> {
    let session = validate_uuid(&value, "sessionId")?;
    let device = validate_uuid(&request.device_id, "deviceId")?;
    auth.require_session(&session)?;
    auth.require_device(&device)?;
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    // Use the same group lock as ready/retry, member removal and stop. A late
    // decoder report cannot mark a stopped or replaced generation as watching.
    let sharing = sqlx::query_scalar::<_, String>("SELECT sharing.id FROM sharing_groups AS sharing JOIN connection_sessions AS session ON session.sharing_id=sharing.id AND session.user_id=sharing.user_id WHERE session.id=$1 AND sharing.user_id=$2 AND sharing.state='active' FOR UPDATE OF sharing")
        .bind(&session).bind(&auth.user_id).fetch_optional(&mut *tx).await.map_err(AppError::from_db)?
        .ok_or_else(|| AppError::Conflict("sharing generation is no longer active".into()))?;
    let now = now_unix();
    let changed=sqlx::query("UPDATE sharing_members AS member SET started_at=COALESCE(started_at,$1),updated_at=$1 WHERE member.user_id=$2 AND member.viewer_device_id=$3 AND member.session_id=$4 AND member.state='accepted' AND EXISTS(SELECT 1 FROM connection_sessions AS session WHERE session.id=member.session_id AND session.user_id=$2 AND session.state='accepted' AND session.requester_device_id=$3 AND session.requester_ready_at=$5)")
        .bind(now).bind(&auth.user_id).bind(device).bind(session).bind(request.requester_ready_at).execute(&mut *tx).await.map_err(AppError::from_db)?.rows_affected();
    if changed != 1 {
        return Err(AppError::Conflict(
            "sharing generation is no longer active".into(),
        ));
    }
    super::sharing::refresh_streaming(&mut tx, &auth.user_id, &sharing, now).await?;
    tx.commit().await.map_err(AppError::from_db)?;
    Ok(StatusCode::NO_CONTENT)
}

/// What one side measured during a session. The viewer sends the round trip
/// and frame rate; the host sends delivery, its settled rate and its ceiling.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionQualityRequest {
    device_id: String,
    #[serde(default)]
    rtt_ms: Option<f32>,
    #[serde(default)]
    fps: Option<f32>,
    #[serde(default)]
    delivered_mbps: Option<f32>,
    #[serde(default)]
    budget_mbps: Option<f32>,
    #[serde(default)]
    ceiling_mbps: Option<f32>,
    #[serde(default)]
    seconds: u32,
}

/// Reports may arrive a little after the session ended, never much later.
const QUALITY_REPORT_WINDOW_SECONDS: i64 = 3_600;

fn quality_value(value: Option<f32>, max: f32, name: &str) -> Result<Option<f32>, AppError> {
    match value {
        Some(value) if !value.is_finite() || !(0.0..=max).contains(&value) => Err(
            AppError::Validation(format!("{name} must be between 0 and {max}")),
        ),
        other => Ok(other),
    }
}

pub async fn quality(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<SessionQualityRequest>,
) -> Result<StatusCode, AppError> {
    let session = validate_uuid(&value, "sessionId")?;
    let device = validate_uuid(&request.device_id, "deviceId")?;
    let rtt = quality_value(request.rtt_ms, 5_000.0, "rttMs")?;
    let fps = quality_value(request.fps, 240.0, "fps")?;
    let delivered = quality_value(request.delivered_mbps, 1_000.0, "deliveredMbps")?;
    let budget = quality_value(request.budget_mbps, 1_000.0, "budgetMbps")?;
    let ceiling = quality_value(request.ceiling_mbps, 1_000.0, "ceilingMbps")?;
    let seconds = i32::try_from(request.seconds.min(86_400)).unwrap_or(86_400);
    // Each side writes only its own measurements.
    let changed = sqlx::query(
        "UPDATE connection_sessions SET \
           quality_rtt_ms = CASE WHEN requester_device_id = $3 THEN COALESCE($4, quality_rtt_ms) ELSE quality_rtt_ms END, \
           quality_fps = CASE WHEN requester_device_id = $3 THEN COALESCE($5, quality_fps) ELSE quality_fps END, \
           quality_delivered_mbps = CASE WHEN host_device_id = $3 THEN COALESCE($6, quality_delivered_mbps) ELSE quality_delivered_mbps END, \
           quality_budget_mbps = CASE WHEN host_device_id = $3 THEN COALESCE($7, quality_budget_mbps) ELSE quality_budget_mbps END, \
           quality_ceiling_mbps = CASE WHEN host_device_id = $3 THEN COALESCE($8, quality_ceiling_mbps) ELSE quality_ceiling_mbps END, \
           quality_seconds = GREATEST(COALESCE(quality_seconds, 0), $9) \
         WHERE id = $1 AND user_id = $2 AND $3 IN (requester_device_id, host_device_id) \
           AND accepted_at IS NOT NULL AND (ended_at IS NULL OR ended_at >= $10)",
    )
    .bind(&session)
    .bind(&auth.user_id)
    .bind(&device)
    .bind(rtt)
    .bind(fps)
    .bind(delivered)
    .bind(budget)
    .bind(ceiling)
    .bind(seconds)
    .bind(now_unix() - QUALITY_REPORT_WINDOW_SECONDS)
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .rows_affected();
    if changed == 1 {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(AppError::NotFound)
    }
}

/// The requester changes its stream while the session runs. The host reads
/// the new values when the requester starts its next native generation.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UpdateStreamRequest {
    device_id: String,
    quality_profile: String,
    #[serde(default = "default_codec")]
    requested_codec: String,
    #[serde(default)]
    requested_stream: Option<crate::models::RequestedStream>,
    #[serde(default)]
    ultra_low_latency: bool,
}

pub async fn update_stream(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<UpdateStreamRequest>,
) -> Result<Json<ConnectionSession>, AppError> {
    let id = validate_uuid(&value, "sessionId")?;
    let device = validate_uuid(&request.device_id, "deviceId")?;
    auth.require_device(&device)?;
    let quality_profile = normalize_quality(&request.quality_profile)?;
    let requested_codec = normalize_codec(&request.requested_codec)?;
    let requested_stream = match request.requested_stream.as_ref() {
        Some(stream) if quality_profile == "custom" => Some(validate_requested_stream(stream)?),
        _ => None,
    };
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    if current.requester_device_id != device {
        return Err(AppError::NotFound);
    }
    if current.sharing_id.is_some() || !matches!(current.state.as_str(), "pending" | "accepted") {
        return Err(AppError::Conflict("the session is no longer active".into()));
    }
    if requested_codec != "auto" {
        let host = devices::fetch_owned(&state, &auth.user_id, &current.host_device_id).await?;
        let requester = devices::fetch_owned(&state, &auth.user_id, &device).await?;
        if !host.codecs.iter().any(|codec| codec == &requested_codec)
            || !requester
                .codecs
                .iter()
                .any(|codec| codec == &requested_codec)
        {
            return Err(AppError::Conflict(format!(
                "both devices must support {requested_codec}"
            )));
        }
        if native_wire_protocol(&host, &requester)? == "snv2" && requested_codec == "hevc" {
            return Err(AppError::Conflict(
                "Cross-platform sessions currently require H.264 or Auto".into(),
            ));
        }
    }
    let changed = sqlx::query(
        "UPDATE connection_sessions SET quality_profile=$1, requested_codec=$2, \
         requested_resolution=$3, requested_fps=$4, requested_bitrate_mbps=$5, updated_at=$6, \
         ultra_low_latency=$10 \
         WHERE id=$7 AND user_id=$8 AND requester_device_id=$9 AND sharing_id IS NULL \
           AND state IN ('pending', 'accepted')",
    )
    .bind(&quality_profile)
    .bind(&requested_codec)
    .bind(
        requested_stream
            .as_ref()
            .map(|stream| stream.resolution.clone()),
    )
    .bind(requested_stream.as_ref().map(|stream| stream.fps))
    .bind(requested_stream.as_ref().map(|stream| stream.bitrate_mbps))
    .bind(now_unix())
    .bind(&id)
    .bind(&auth.user_id)
    .bind(&device)
    .bind(request.ultra_low_latency)
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .rows_affected();
    if changed != 1 {
        return Err(AppError::Conflict("the session is no longer active".into()));
    }
    Ok(Json(fetch_owned(&state, &auth.user_id, &id).await?))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListSessionsQuery {
    host_device_id: String,
    #[serde(default = "default_active_state")]
    state: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeSessionCredentials {
    access_mode: SessionAccess,
    session_id: String,
    device_id: String,
    peer_device_id: String,
    peer_route_address: String,
    base_port: u16,
    expires_at: i64,
    session_token: String,
    wire_protocol: &'static str,
}

pub async fn list(
    State(state): State<AppState>,
    auth: AuthContext,
    Query(query): Query<ListSessionsQuery>,
) -> Result<Json<Page<ConnectionSession>>, AppError> {
    let host_id = validate_uuid(&query.host_device_id, "hostDeviceId")?;
    // Confirm ownership before querying session rows. This deliberately returns
    // the same not-found response as the rest of the device API for another
    // account's device identifier.
    devices::fetch_owned(&state, &auth.user_id, &host_id).await?;
    let requested_state = query.state.trim().to_ascii_lowercase();
    let rows = match requested_state.as_str() {
        "active" => sqlx::query(
            "SELECT * FROM connection_sessions WHERE user_id = $1 AND host_device_id = $2 \
                 AND state IN ('pending', 'accepted') ORDER BY created_at DESC, id DESC LIMIT 20",
        )
        .bind(&auth.user_id)
        .bind(&host_id)
        .fetch_all(&state.pool)
        .await
        .map_err(AppError::from_db)?,
        "pending" | "accepted" | "rejected" | "disconnected" | "expired" => sqlx::query(
            "SELECT * FROM connection_sessions WHERE user_id = $1 AND host_device_id = $2 \
                 AND state = $3 ORDER BY created_at DESC, id DESC LIMIT 20",
        )
        .bind(&auth.user_id)
        .bind(&host_id)
        .bind(&requested_state)
        .fetch_all(&state.pool)
        .await
        .map_err(AppError::from_db)?,
        _ => {
            return Err(AppError::Validation(
                "state must be active, pending, accepted, rejected, disconnected, or expired"
                    .into(),
            ));
        }
    };
    let items = rows
        .into_iter()
        .map(row_to_session)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Json(Page {
        items,
        next_cursor: None,
    }))
}

pub async fn create(
    State(state): State<AppState>,
    auth: AuthContext,
    ApiJson(request): ApiJson<CreateSessionRequest>,
) -> Result<Response, AppError> {
    let host_id = validate_uuid(&request.host_device_id, "hostDeviceId")?;
    let host = devices::fetch_owned(&state, &auth.user_id, &host_id).await?;
    ensure_device_online(&state, &host)?;
    let requester_id = match request.requester_device_id {
        Some(id) => validate_uuid(&id, "requesterDeviceId")?,
        None => most_recent_requester(&state, &auth.user_id, &host_id).await?,
    };
    if requester_id == host_id {
        return Err(AppError::Validation(
            "requesterDeviceId and hostDeviceId must differ".into(),
        ));
    }
    let requester = devices::fetch_owned(&state, &auth.user_id, &requester_id).await?;
    ensure_device_online(&state, &requester)?;
    if request.access_mode == SessionAccess::ViewOnly
        && (!supports_view_only(&host.sanser_version)
            || !supports_view_only(&requester.sanser_version))
    {
        return Err(AppError::Conflict(
            "View-only sessions require Sanser 2.1.22 or newer on both computers".into(),
        ));
    }

    let quality_profile = normalize_quality(&request.quality_profile)?;
    let requested_codec = normalize_codec(&request.requested_codec)?;
    // Only the Custom profile carries values; presets stay presets.
    let requested_stream = match request.requested_stream.as_ref() {
        Some(stream) if quality_profile == "custom" => Some(validate_requested_stream(stream)?),
        _ => None,
    };
    if requested_codec != "auto"
        && (!host.codecs.iter().any(|codec| codec == &requested_codec)
            || !requester
                .codecs
                .iter()
                .any(|codec| codec == &requested_codec))
    {
        return Err(AppError::Conflict(format!(
            "both devices must support {requested_codec}"
        )));
    }
    let wire_protocol = native_wire_protocol(&host, &requester)?;
    if wire_protocol == "snv2" && requested_codec == "hevc" {
        return Err(AppError::Conflict(
            "Cross-platform sessions currently require H.264 or Auto".into(),
        ));
    }
    // Relay checks removed as TURN is deprecated.
    // Validate the pair now so the UI never creates a request that can only
    // fail later when the host attempts to accept it.
    select_transport(None, request.network_mode, &host, &requester)?;

    // Serialize session creation for both devices. The previous COUNT followed
    // by an independent INSERT allowed two concurrent requests to create
    // overlapping active sessions before either row became visible.
    let mut transaction = state.pool.begin().await.map_err(AppError::from_db)?;
    // Locks every record of both computers, then checks the computers as a
    // whole: a computer viewing another one is not free to be viewed itself.
    let busy = devices::computers_busy(
        &mut transaction,
        &auth.user_id,
        &[&requester_id, &host_id],
        true,
    )
    .await?;
    let present = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM devices WHERE user_id = $1 AND id IN ($2, $3)",
    )
    .bind(&auth.user_id)
    .bind(&requester_id)
    .bind(&host_id)
    .fetch_one(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    if present != 2 {
        return Err(AppError::Conflict(
            "one of the session devices changed while the request was being created".into(),
        ));
    }
    if busy {
        return Err(AppError::Conflict(
            "one of the devices already has an active session".into(),
        ));
    }

    let now = now_unix();
    let id = Uuid::new_v4().to_string();
    sqlx::query(
        "INSERT INTO connection_sessions \
         (id, user_id, requester_device_id, host_device_id, state, network_mode, \
          quality_profile, requested_codec, selected_transport, created_at, updated_at, \
          accepted_at, ended_at, disconnect_reason) \
         VALUES ($1, $2, $3, $4, 'pending', $5, $6, $7, NULL, $8, $9, NULL, NULL, NULL)",
    )
    .bind(&id)
    .bind(&auth.user_id)
    .bind(&requester_id)
    .bind(&host_id)
    .bind(network_mode_str(request.network_mode))
    .bind(&quality_profile)
    .bind(&requested_codec)
    .bind(now)
    .bind(now)
    .execute(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    sqlx::query(
        "UPDATE connection_sessions SET access_mode=$1, ultra_low_latency=$4 \
         WHERE id=$2 AND user_id=$3",
    )
    .bind(request.access_mode.as_str())
    .bind(&id)
    .bind(&auth.user_id)
    .bind(request.ultra_low_latency)
    .execute(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    if let Some(stream) = &requested_stream {
        sqlx::query(
            "UPDATE connection_sessions SET requested_resolution=$1, requested_fps=$2, \
             requested_bitrate_mbps=$3 WHERE id=$4 AND user_id=$5",
        )
        .bind(&stream.resolution)
        .bind(stream.fps)
        .bind(stream.bitrate_mbps)
        .bind(&id)
        .bind(&auth.user_id)
        .execute(&mut *transaction)
        .await
        .map_err(AppError::from_db)?;
    }
    transaction.commit().await.map_err(AppError::from_db)?;
    let session = fetch_owned(&state, &auth.user_id, &id).await?;
    events::publish(
        &state,
        &auth.user_id,
        Some(&id),
        "session.requested",
        serde_json::json!({
            "sessionId": id,
            "requesterDeviceId": requester_id,
            "hostDeviceId": host_id
        }),
    )
    .await?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "session.create",
        Some("connection_session"),
        Some(&id),
        serde_json::json!({"networkMode": network_mode_str(request.network_mode)}),
    )
    .await;
    Ok((StatusCode::CREATED, Json(session)).into_response())
}

pub async fn get(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    Path(id): Path<String>,
) -> Result<Json<ConnectionSession>, AppError> {
    let id = validate_uuid(&id, "id")?;
    auth.require_session(&id)?;
    Ok(Json(fetch_owned(&state, &auth.user_id, &id).await?))
}

pub async fn credentials(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    Path(id): Path<String>,
    Query(query): Query<NativeCredentialsQuery>,
) -> Result<Response, AppError> {
    let id = validate_uuid(&id, "id")?;
    let device_id = validate_uuid(&query.device_id, "deviceId")?;
    auth.require_session(&id)?;
    auth.require_device(&device_id)?;
    let session = fetch_owned(&state, &auth.user_id, &id).await?;
    if session.state != "accepted" {
        return Err(AppError::Conflict(
            "native credentials require an accepted session".into(),
        ));
    }
    if session.selected_transport.as_deref() != Some("native") {
        return Err(AppError::Conflict(
            "native credentials require the authenticated native transport".into(),
        ));
    }

    let peer_device_id = if device_id == session.requester_device_id {
        session.host_device_id.clone()
    } else if device_id == session.host_device_id {
        session.requester_device_id.clone()
    } else {
        return Err(AppError::Forbidden);
    };
    let device = devices::fetch_session_device(&state, &auth.user_id, &device_id).await?;
    let peer = devices::fetch_session_device(&state, &auth.user_id, &peer_device_id).await?;
    if !device.native_transport || !peer.native_transport {
        return Err(AppError::Conflict(
            "both session devices must support the native transport".into(),
        ));
    }
    ensure_device_online(&state, &device)?;
    ensure_device_online(&state, &peer)?;
    // Candidate gathering selects the actual direct endpoint, while relay mode
    // targets a local loopback bridge. Keep this compatibility field bounded
    // even when a relay-capable peer has no advertisable LAN address.
    let wire_protocol = if session.sharing_id.is_some() {
        "snv2"
    } else if device_id == session.host_device_id {
        native_wire_protocol(&device, &peer)?
    } else {
        native_wire_protocol(&peer, &device)?
    };
    let peer_route_address = peer.route_address.unwrap_or_else(|| "127.0.0.1".into());
    let credential_epoch = session.requester_ready_at.ok_or_else(|| {
        AppError::Conflict(
            "requester must announce native readiness before credentials are issued".into(),
        )
    })?;
    let expires_at = credential_epoch
        .checked_add(
            i64::try_from(state.config.session_credential_ttl.as_secs())
                .map_err(|_| AppError::Internal)?,
        )
        .ok_or(AppError::Internal)?;
    if expires_at <= now_unix() {
        return Err(AppError::Conflict(
            "native session credential has expired; announce readiness again".into(),
        ));
    }
    let mut session_token = derive_session_token(
        state.config.session_credential_key.as_slice(),
        &session.id,
        &session.requester_device_id,
        &session.host_device_id,
        credential_epoch,
        expires_at,
    )?;
    session_token = permission_token(
        state.config.session_credential_key.as_slice(),
        session.access_mode,
        session_token,
    )?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "session.native_credentials.issue",
        Some("connection_session"),
        Some(&session.id),
        serde_json::json!({
            "deviceId": device_id,
            "peerDeviceId": peer_device_id,
            "expiresAt": expires_at
        }),
    )
    .await;

    Ok((
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::PRAGMA, "no-cache"),
        ],
        Json(NativeSessionCredentials {
            access_mode: session.access_mode,
            session_id: session.id,
            device_id,
            peer_device_id,
            peer_route_address,
            base_port: state.config.native_base_port,
            expires_at,
            session_token,
            wire_protocol,
        }),
    )
        .into_response())
}

pub async fn native_ready(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    Path(id): Path<String>,
    ApiJson(request): ApiJson<NativeReadyRequest>,
) -> Result<Json<ConnectionSession>, AppError> {
    let id = validate_uuid(&id, "id")?;
    let device_id = validate_uuid(&request.device_id, "deviceId")?;
    auth.require_session(&id)?;
    auth.require_device(&device_id)?;
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    if current.state != "accepted" {
        return Err(AppError::Conflict(format!(
            "native readiness requires an accepted session; current state is {}",
            current.state
        )));
    }
    if current.selected_transport.as_deref() != Some("native") {
        return Err(AppError::Conflict(
            "native readiness requires the selected native transport".into(),
        ));
    }
    if device_id != current.requester_device_id {
        return Err(AppError::Forbidden);
    }
    let requester = devices::fetch_session_device(&state, &auth.user_id, &device_id).await?;
    let host = devices::fetch_owned(&state, &auth.user_id, &current.host_device_id).await?;
    ensure_device_online(&state, &requester)?;
    ensure_device_online(&state, &host)?;

    let now = now_unix();
    // Recheck every session invariant in the write itself. A concurrent
    // transition then affects zero rows and is reported as a conflict below.
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    if let Some(sharing) = &current.sharing_id {
        sqlx::query("SELECT id FROM sharing_groups WHERE id=$1 AND user_id=$2 FOR UPDATE")
            .bind(sharing)
            .bind(&auth.user_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(AppError::from_db)?;
    }
    let updated = sqlx::query(
        "UPDATE connection_sessions SET requester_ready_at = \
         GREATEST(COALESCE(requester_ready_at + 1, $1), $1), \
         updated_at = $2 WHERE id = $3 AND user_id = $4 AND requester_device_id = $5 \
         AND state = 'accepted' AND selected_transport = 'native'",
    )
    .bind(now)
    .bind(now)
    .bind(&id)
    .bind(&auth.user_id)
    .bind(&device_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if updated.rows_affected() != 1 {
        return Err(AppError::Conflict(
            "session state changed before native readiness was recorded".into(),
        ));
    }
    sqlx::query("UPDATE sharing_members SET started_at=NULL WHERE session_id=$1 AND user_id=$2 AND state='accepted'")
        .bind(&id).bind(&auth.user_id).execute(&mut *tx).await.map_err(AppError::from_db)?;
    if let Some(sharing) = &current.sharing_id {
        super::sharing::refresh_streaming(&mut tx, &auth.user_id, sharing, now).await?;
    }
    tx.commit().await.map_err(AppError::from_db)?;
    events::publish(
        &state,
        &auth.user_id,
        Some(&id),
        "session.native_ready",
        serde_json::json!({"sessionId": id, "requesterDeviceId": device_id}),
    )
    .await?;
    Ok(Json(fetch_owned(&state, &auth.user_id, &id).await?))
}

pub async fn accept(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(id): Path<String>,
    body: Bytes,
) -> Result<Json<ConnectionSession>, AppError> {
    let id = validate_uuid(&id, "id")?;
    // Older hosts send no body. Only a guest session needs one.
    let request: AcceptSessionRequest = if body.iter().all(u8::is_ascii_whitespace) {
        AcceptSessionRequest::default()
    } else {
        serde_json::from_slice(&body)
            .map_err(|error| AppError::Validation(format!("invalid JSON payload: {error}")))?
    };
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    if current.state != "pending" {
        return Err(AppError::Conflict(
            "only a pending session can be accepted".into(),
        ));
    }
    let access_mode = if current.guest.is_some() {
        // A guest is never accepted implicitly: an older host (or any
        // auto-accept rule) that does not confirm the guest is refused.
        if !request.guest_confirmed {
            return Err(AppError::Conflict(
                "This request is from a guest. Update Sanser on this computer to review and accept it."
                    .into(),
            ));
        }
        request.access_mode.unwrap_or(SessionAccess::ViewOnly)
    } else {
        if request
            .access_mode
            .is_some_and(|mode| mode != current.access_mode)
        {
            return Err(AppError::Validation(
                "accessMode can only be chosen when accepting a guest".into(),
            ));
        }
        current.access_mode
    };
    let host = devices::fetch_owned(&state, &auth.user_id, &current.host_device_id).await?;
    let requester =
        devices::fetch_session_device(&state, &auth.user_id, &current.requester_device_id).await?;
    ensure_device_online(&state, &host)?;
    ensure_device_online(&state, &requester)?;
    let selected_transport = select_transport(None, current.network_mode, &host, &requester)?;
    let now = now_unix();
    let updated = sqlx::query(
        "UPDATE connection_sessions SET state = 'accepted', selected_transport = $1, \
         accepted_at = $2, updated_at = $3, access_mode = $6 \
         WHERE id = $4 AND user_id = $5 AND state = 'pending'",
    )
    .bind(&selected_transport)
    .bind(now)
    .bind(now)
    .bind(&id)
    .bind(&auth.user_id)
    .bind(access_mode.as_str())
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if updated.rows_affected() != 1 {
        return Err(AppError::Conflict(
            "session state changed concurrently".into(),
        ));
    }
    sqlx::query(
        "UPDATE devices SET streaming = TRUE, updated_at = $1 WHERE id = $2 AND user_id = $3",
    )
    .bind(now)
    .bind(&current.host_device_id)
    .bind(&auth.user_id)
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    events::publish(
        &state,
        &auth.user_id,
        Some(&id),
        "session.accepted",
        serde_json::json!({"sessionId": id, "transport": selected_transport}),
    )
    .await?;
    Ok(Json(fetch_owned(&state, &auth.user_id, &id).await?))
}

pub async fn reject(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(id): Path<String>,
) -> Result<StatusCode, AppError> {
    let id = validate_uuid(&id, "id")?;
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    if current.state != "pending" {
        return Err(AppError::Conflict(
            "only a pending session can be rejected".into(),
        ));
    }
    transition_to_ended(&state, &auth, &current, "rejected", None).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn disconnect(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    Path(id): Path<String>,
) -> Result<StatusCode, AppError> {
    let id = validate_uuid(&id, "id")?;
    auth.require_session(&id)?;
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    if matches!(
        current.state.as_str(),
        "disconnected" | "rejected" | "expired"
    ) {
        return Ok(StatusCode::NO_CONTENT);
    }
    transition_to_ended(&state, &auth, &current, "disconnected", None).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub(crate) async fn transition_to_ended(
    state: &AppState,
    auth: &AuthContext,
    current: &ConnectionSession,
    new_state: &str,
    reason: Option<String>,
) -> Result<(), AppError> {
    let reason = reason
        .map(|reason| {
            let reason = reason.trim();
            if reason.chars().count() > 240 || reason.chars().any(char::is_control) {
                Err(AppError::Validation(
                    "reason must contain no more than 240 printable characters".into(),
                ))
            } else if reason.is_empty() {
                Ok(None)
            } else {
                Ok(Some(reason.to_owned()))
            }
        })
        .transpose()?
        .flatten();
    let now = now_unix();
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    if let Some(sharing) = &current.sharing_id {
        sqlx::query("SELECT id FROM sharing_groups WHERE id=$1 AND user_id=$2 FOR UPDATE")
            .bind(sharing)
            .bind(&auth.user_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(AppError::from_db)?;
    }
    let updated = sqlx::query(
        "UPDATE connection_sessions SET state = $1, ended_at = $2, updated_at = $3, \
         disconnect_reason = $4 WHERE id = $5 AND user_id = $6 AND state IN ('pending', 'accepted')",
    )
    .bind(new_state)
    .bind(now)
    .bind(now)
    .bind(&reason)
    .bind(&current.id)
    .bind(&auth.user_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if updated.rows_affected() != 1 {
        return Err(AppError::Conflict(
            "session state changed concurrently".into(),
        ));
    }
    sqlx::query("UPDATE sharing_members SET state='removed',updated_at=$1 WHERE session_id=$2 AND user_id=$3 AND state='accepted'")
        .bind(now).bind(&current.id).bind(&auth.user_id).execute(&mut *tx).await.map_err(AppError::from_db)?;
    sqlx::query(
        "UPDATE devices SET streaming = EXISTS(SELECT 1 FROM connection_sessions WHERE host_device_id=$2 AND user_id=$3 AND state='accepted'), updated_at = $1 WHERE id = $2 AND user_id = $3",
    )
    .bind(now)
    .bind(&current.host_device_id)
    .bind(&auth.user_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if let Some(guest) = &current.guest {
        // A support session ends with its connection: the guest token and the
        // temporary guest device stop working immediately.
        super::guest::end_guest_access(&mut tx, &auth.user_id, &guest.grant_id, now).await?;
    }
    tx.commit().await.map_err(AppError::from_db)?;
    events::publish(
        state,
        &auth.user_id,
        Some(&current.id),
        &format!("session.{new_state}"),
        serde_json::json!({"sessionId": current.id, "reason": reason}),
    )
    .await?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        &format!("session.{new_state}"),
        Some("connection_session"),
        Some(&current.id),
        serde_json::json!({}),
    )
    .await;
    Ok(())
}

pub(crate) async fn fetch_owned(
    state: &AppState,
    user_id: &str,
    id: &str,
) -> Result<ConnectionSession, AppError> {
    let row = sqlx::query("SELECT * FROM connection_sessions WHERE id = $1 AND user_id = $2")
        .bind(id)
        .bind(user_id)
        .fetch_optional(&state.pool)
        .await
        .map_err(AppError::from_db)?
        .ok_or(AppError::NotFound)?;
    row_to_session(row)
}

fn row_to_session(row: sqlx::postgres::PgRow) -> Result<ConnectionSession, AppError> {
    let network_mode: String = row.try_get("network_mode").map_err(AppError::from_db)?;
    Ok(ConnectionSession {
        id: row.try_get("id").map_err(AppError::from_db)?,
        requester_device_id: row
            .try_get("requester_device_id")
            .map_err(AppError::from_db)?,
        host_device_id: row.try_get("host_device_id").map_err(AppError::from_db)?,
        state: row.try_get("state").map_err(AppError::from_db)?,
        access_mode: match row
            .try_get::<String, _>("access_mode")
            .map_err(AppError::from_db)?
            .as_str()
        {
            "control" => SessionAccess::Control,
            "view-only" => SessionAccess::ViewOnly,
            _ => return Err(AppError::Internal),
        },
        sharing_id: row.try_get("sharing_id").map_err(AppError::from_db)?,
        network_mode: parse_network_mode(&network_mode)?,
        quality_profile: row.try_get("quality_profile").map_err(AppError::from_db)?,
        requested_codec: row.try_get("requested_codec").map_err(AppError::from_db)?,
        ultra_low_latency: row
            .try_get("ultra_low_latency")
            .map_err(AppError::from_db)?,
        requested_stream: match (
            row.try_get::<Option<String>, _>("requested_resolution")
                .map_err(AppError::from_db)?,
            row.try_get::<Option<i32>, _>("requested_fps")
                .map_err(AppError::from_db)?,
            row.try_get::<Option<i32>, _>("requested_bitrate_mbps")
                .map_err(AppError::from_db)?,
        ) {
            (Some(resolution), Some(fps), Some(bitrate_mbps)) => {
                Some(crate::models::RequestedStream {
                    resolution,
                    fps,
                    bitrate_mbps,
                })
            }
            _ => None,
        },
        selected_transport: row
            .try_get("selected_transport")
            .map_err(AppError::from_db)?,
        created_at: row.try_get("created_at").map_err(AppError::from_db)?,
        updated_at: row.try_get("updated_at").map_err(AppError::from_db)?,
        accepted_at: row.try_get("accepted_at").map_err(AppError::from_db)?,
        requester_ready_at: row
            .try_get("requester_ready_at")
            .map_err(AppError::from_db)?,
        ended_at: row.try_get("ended_at").map_err(AppError::from_db)?,
        disconnect_reason: row
            .try_get("disconnect_reason")
            .map_err(AppError::from_db)?,
        guest: row
            .try_get::<Option<String>, _>("guest_grant_id")
            .map_err(AppError::from_db)?
            .map(|grant_id| {
                Ok::<_, AppError>(crate::models::SessionGuest {
                    grant_id,
                    name: row
                        .try_get::<Option<String>, _>("guest_name")
                        .map_err(AppError::from_db)?
                        .unwrap_or_else(|| "Guest".into()),
                    friend: row.try_get("friend").map_err(AppError::from_db)?,
                })
            })
            .transpose()?,
        shared_region: row
            .try_get::<Option<String>, _>("shared_region_json")
            .map_err(AppError::from_db)?
            .and_then(|raw| serde_json::from_str(&raw).ok()),
    })
}

async fn most_recent_requester(
    state: &AppState,
    user_id: &str,
    host_id: &str,
) -> Result<String, AppError> {
    sqlx::query_scalar::<_, String>(
        "SELECT id FROM devices WHERE user_id = $1 AND id != $2 AND online = TRUE AND device_role = 'client' AND guest_grant_id IS NULL \
         ORDER BY last_seen_at DESC, id DESC LIMIT 1",
    )
    .bind(user_id)
    .bind(host_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or_else(|| {
        AppError::Validation(
            "requesterDeviceId is required when no other online device is registered".into(),
        )
    })
}

pub(crate) fn native_wire_protocol(
    host: &Device,
    requester: &Device,
) -> Result<&'static str, AppError> {
    if host.device_role != "host" || requester.device_role != "client" {
        return Err(AppError::Conflict(
            "The target must be a host and the requester must be a client".into(),
        ));
    }
    if host.platform.to_ascii_lowercase().starts_with("windows")
        && requester.platform.to_ascii_lowercase().starts_with("mac")
    {
        return Ok("legacy");
    }
    if host.cross_platform && requester.cross_platform {
        return Ok("snv2");
    }
    Err(AppError::Conflict(
        "Install the bidirectional Sanser engines on both computers".into(),
    ))
}

fn permission_token(key: &[u8], access: SessionAccess, token: String) -> Result<String, AppError> {
    if access == SessionAccess::Control {
        return Ok(token);
    }
    let mut mac = Hmac::<Sha256>::new_from_slice(key).map_err(|_| AppError::Internal)?;
    mac.update(b"sanser-view-only-session-v1\0");
    mac.update(token.as_bytes());
    Ok(URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes()))
}

pub(crate) fn supports_view_only(version: &str) -> bool {
    let parts = version
        .split('.')
        .map(str::parse::<u32>)
        .collect::<Result<Vec<_>, _>>();
    parts.is_ok_and(|parts| parts.len() == 3 && (parts[0], parts[1], parts[2]) >= (2, 1, 22))
}

pub(crate) fn select_transport(
    requested: Option<&str>,
    mode: NetworkMode,
    host: &Device,
    requester: &Device,
) -> Result<String, AppError> {
    native_wire_protocol(host, requester)?;
    let selected = requested.map_or_else(
        || {
            if mode != NetworkMode::Manual && host.native_transport && requester.native_transport {
                "native"
            } else {
                "webrtc"
            }
        },
        str::trim,
    );
    match selected {
        "native"
            if mode != NetworkMode::Manual
                && host.native_transport
                && requester.native_transport =>
        {
            Ok(selected.into())
        }
        "webrtc" if host.webrtc && requester.webrtc => Ok(selected.into()),
        "native" | "webrtc" => Err(AppError::Conflict(
            "selected transport is not supported by both devices".into(),
        )),
        _ => Err(AppError::Validation(
            "selectedTransport must be native or webrtc".into(),
        )),
    }
}

pub(crate) fn ensure_device_online(state: &AppState, device: &Device) -> Result<(), AppError> {
    let offline_before = now_unix().saturating_sub(
        i64::try_from(state.config.device_offline_after.as_secs()).unwrap_or(i64::MAX),
    );
    if !device.online
        || device
            .last_seen_at
            .is_none_or(|last_seen| last_seen < offline_before)
    {
        return Err(AppError::Conflict(format!(
            "device {} is offline",
            device.id
        )));
    }
    Ok(())
}

fn normalize_quality(value: &str) -> Result<String, AppError> {
    let value = value.trim().to_ascii_lowercase();
    if matches!(
        value.as_str(),
        "auto" | "competitive" | "balanced" | "quality" | "custom"
    ) {
        Ok(value)
    } else {
        Err(AppError::Validation(
            "qualityProfile must be auto, competitive, balanced, quality, or custom".into(),
        ))
    }
}

fn validate_requested_stream(
    stream: &crate::models::RequestedStream,
) -> Result<crate::models::RequestedStream, AppError> {
    let resolution = stream.resolution.trim().to_ascii_lowercase();
    if !matches!(
        resolution.as_str(),
        "auto" | "720p" | "1080p" | "1440p" | "2160p"
    ) {
        return Err(AppError::Validation(
            "requestedStream.resolution must be auto, 720p, 1080p, 1440p, or 2160p".into(),
        ));
    }
    if !(30..=120).contains(&stream.fps) {
        return Err(AppError::Validation(
            "requestedStream.fps must be between 30 and 120".into(),
        ));
    }
    if !(1..=200).contains(&stream.bitrate_mbps) {
        return Err(AppError::Validation(
            "requestedStream.bitrateMbps must be between 1 and 200".into(),
        ));
    }
    Ok(crate::models::RequestedStream {
        resolution,
        fps: stream.fps,
        bitrate_mbps: stream.bitrate_mbps,
    })
}

fn normalize_codec(value: &str) -> Result<String, AppError> {
    let value = value.trim().to_ascii_lowercase();
    if matches!(value.as_str(), "auto" | "h264" | "hevc") {
        Ok(value)
    } else {
        Err(AppError::Validation(
            "requestedCodec must be auto, h264, or hevc".into(),
        ))
    }
}

pub(crate) fn parse_network_mode(value: &str) -> Result<NetworkMode, AppError> {
    match value {
        "auto" => Ok(NetworkMode::Auto),
        "direct" | "directonly" => Ok(NetworkMode::DirectOnly),
        "manual" => Ok(NetworkMode::Manual),
        "relay" => Ok(NetworkMode::Relay),
        _ => {
            tracing::error!(value, "stored session has an invalid network mode");
            Err(AppError::Internal)
        }
    }
}

pub(crate) const fn network_mode_str(mode: NetworkMode) -> &'static str {
    match mode {
        NetworkMode::Auto => "auto",
        NetworkMode::DirectOnly => "direct",
        NetworkMode::Relay => "relay",
        NetworkMode::Manual => "manual",
    }
}

pub(crate) fn validate_uuid(value: &str, field: &str) -> Result<String, AppError> {
    Uuid::parse_str(value.trim())
        .map(|id| id.to_string())
        .map_err(|_| AppError::Validation(format!("{field} must be a UUID")))
}

fn derive_session_token(
    key: &[u8],
    session_id: &str,
    requester_device_id: &str,
    host_device_id: &str,
    credential_epoch: i64,
    expires_at: i64,
) -> Result<String, AppError> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).map_err(|_| AppError::Internal)?;
    mac.update(b"sanser-native-session-credential-v1\0");
    for field in [session_id, requester_device_id, host_device_id] {
        let length = u32::try_from(field.len()).map_err(|_| AppError::Internal)?;
        mac.update(&length.to_be_bytes());
        mac.update(field.as_bytes());
    }
    mac.update(&credential_epoch.to_be_bytes());
    mac.update(&expires_at.to_be_bytes());
    Ok(URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes()))
}

fn default_quality() -> String {
    "auto".into()
}

fn default_codec() -> String {
    "auto".into()
}

fn default_active_state() -> String {
    "active".into()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn permission_is_bound_to_the_native_credential() -> Result<(), AppError> {
        let key = [7; 32];
        let token = "original-native-token".to_owned();
        assert_eq!(
            permission_token(&key, SessionAccess::Control, token.clone())?,
            token
        );
        let viewing = permission_token(&key, SessionAccess::ViewOnly, token.clone())?;
        assert_ne!(viewing, token);
        assert_eq!(
            permission_token(&key, SessionAccess::ViewOnly, token)?,
            viewing
        );
        Ok(())
    }
    #[test]
    fn view_only_cannot_be_silently_downgraded_by_an_old_host() {
        assert!(!supports_view_only("2.1.21"));
        assert!(!supports_view_only("future"));
        assert!(!supports_view_only("2.1.22-beta"));
        assert!(supports_view_only("2.1.22"));
        assert!(supports_view_only("2.2.1"));
        assert!(
            serde_json::from_str::<CreateSessionRequest>(
                r#"{"hostDeviceId":"h","accessMode":"view-only"}"#
            )
            .is_ok()
        );
        assert!(
            serde_json::from_str::<CreateSessionRequest>(
                r#"{"hostDeviceId":"h","accessMode":"admin"}"#
            )
            .is_err()
        );
    }

    fn device(platform: &str, role: &str, cross_platform: bool) -> Device {
        Device {
            computer_id: None,
            id: "test".into(),
            name: "test".into(),
            platform: platform.into(),
            device_role: role.into(),
            cross_platform,
            os_version: String::new(),
            gpu: String::new(),
            sanser_version: "2.1.21".into(),
            protocol_version: 2,
            online: true,
            streaming: false,
            pinned: false,
            route_address: None,
            network_quality: None,
            latency_ms: None,
            codecs: vec!["h264".into()],
            native_transport: true,
            webrtc: false,
            audio: false,
            gamepad: false,
            last_seen_at: Some(1),
            wake_on_lan: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    #[test]
    fn negotiates_all_four_platform_pairs_and_preserves_legacy() {
        for host_platform in ["Windows", "macOS"] {
            for client_platform in ["Windows", "macOS"] {
                let host = device(host_platform, "host", true);
                let client = device(client_platform, "client", true);
                let expected = if host_platform == "Windows" && client_platform == "macOS" {
                    "legacy"
                } else {
                    "snv2"
                };
                assert_eq!(
                    native_wire_protocol(&host, &client).expect("compatible pair"),
                    expected
                );
            }
        }
        assert_eq!(
            native_wire_protocol(
                &device("Windows", "host", false),
                &device("macOS", "client", false)
            )
            .expect("legacy"),
            "legacy"
        );
    }

    #[test]
    fn rejects_wrong_roles_and_unverified_cross_platform_engines() {
        let host = device("macOS", "host", true);
        assert!(native_wire_protocol(&host, &device("Windows", "client", false)).is_err());
        assert!(native_wire_protocol(&host, &device("Windows", "host", true)).is_err());
        assert!(
            native_wire_protocol(
                &device("macOS", "client", true),
                &device("Windows", "client", true)
            )
            .is_err()
        );
    }

    #[test]
    fn direct_mode_uses_the_database_and_desktop_wire_value() {
        assert_eq!(
            parse_network_mode("direct").expect("direct network mode"),
            NetworkMode::DirectOnly
        );
        assert_eq!(network_mode_str(NetworkMode::DirectOnly), "direct");
    }

    #[test]
    fn native_session_token_is_stable_bound_and_opaque() {
        let key = [0xA5; 32];
        let session = "018f4d89-5e8b-7a80-bd1e-cb7cb9f43189";
        let requester = "018f4d89-5e8b-7a80-bd1e-cb7cb9f43190";
        let host = "018f4d89-5e8b-7a80-bd1e-cb7cb9f43191";
        let token = derive_session_token(&key, session, requester, host, 1_000, 1_060)
            .expect("session token");
        assert_eq!(token.len(), 43);
        assert_eq!(
            token,
            derive_session_token(&key, session, requester, host, 1_000, 1_060)
                .expect("same session token")
        );
        assert_ne!(
            token,
            derive_session_token(&key, session, requester, host, 1_000, 1_061)
                .expect("expiry-bound token")
        );
        assert_ne!(
            token,
            derive_session_token(&key, session, host, requester, 1_000, 1_060)
                .expect("device-bound token")
        );
        assert!(!token.contains(session));
        assert!(!token.contains(requester));
        assert!(!token.contains(host));
    }
}
