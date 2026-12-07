use std::{collections::BTreeSet, net::IpAddr};

use axum::{
    Json,
    extract::{Path, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AuthContext, SessionAuth, audit, clean_label},
    config::{PROTOCOL_VERSION, SANSER_VERSION},
    error::{ApiJson, AppError},
    events,
    models::{Device, Page},
    state::AppState,
    time::now_unix,
};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RegisterDeviceRequest {
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    computer_id: Option<String>,
    name: String,
    platform: String,
    #[serde(default)]
    device_role: Option<String>,
    #[serde(default)]
    cross_platform: bool,
    #[serde(default)]
    os_version: String,
    #[serde(default)]
    gpu: String,
    #[serde(default = "default_version", alias = "version")]
    sanser_version: String,
    #[serde(default = "default_protocol_version")]
    protocol_version: u8,
    #[serde(default = "default_codecs")]
    codecs: Vec<String>,
    #[serde(default)]
    native_transport: bool,
    #[serde(default = "default_true", alias = "webRtc")]
    webrtc: bool,
    #[serde(default = "default_true")]
    audio: bool,
    #[serde(default)]
    gamepad: bool,
    #[serde(default)]
    route_address: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HeartbeatRequest {
    device_id: String,
    #[serde(default)]
    streaming: bool,
    #[serde(default)]
    route_address: Option<String>,
    #[serde(default)]
    network_quality: Option<String>,
    #[serde(default)]
    latency_ms: Option<i64>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OfflineRequest {
    device_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UpdateDeviceRequest {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    pinned: Option<bool>,
}

#[derive(Debug, Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListQuery {
    #[serde(default)]
    cursor: Option<String>,
    #[serde(default)]
    limit: Option<u16>,
}

#[derive(Serialize, Deserialize)]
struct DeviceCursor {
    updated_at: i64,
    id: String,
}

pub async fn list(
    State(state): State<AppState>,
    auth: AuthContext,
    Query(query): Query<ListQuery>,
) -> Result<Json<Page<Device>>, AppError> {
    let limit = i64::from(query.limit.unwrap_or(50).clamp(1, 100));
    let cursor = query.cursor.as_deref().map(decode_cursor).transpose()?;
    let rows = if let Some(cursor) = cursor {
        sqlx::query(
            "SELECT * FROM devices WHERE user_id = $1 AND guest_grant_id IS NULL AND \
             (updated_at < $2 OR (updated_at = $3 AND id < $4)) \
             ORDER BY updated_at DESC, id DESC LIMIT $5",
        )
        .bind(&auth.user_id)
        .bind(cursor.updated_at)
        .bind(cursor.updated_at)
        .bind(cursor.id)
        .bind(limit + 1)
        .fetch_all(&state.pool)
        .await
        .map_err(AppError::from_db)?
    } else {
        sqlx::query(
            "SELECT * FROM devices WHERE user_id = $1 AND guest_grant_id IS NULL \
             ORDER BY updated_at DESC, id DESC LIMIT $2",
        )
        .bind(&auth.user_id)
        .bind(limit + 1)
        .fetch_all(&state.pool)
        .await
        .map_err(AppError::from_db)?
    };

    let has_more = rows.len() > usize::try_from(limit).unwrap_or(100);
    let mut items = rows
        .into_iter()
        .take(usize::try_from(limit).unwrap_or(100))
        .map(row_to_device)
        .collect::<Result<Vec<_>, _>>()?;
    let next_cursor = if has_more {
        items.last().map(encode_cursor).transpose()?
    } else {
        None
    };
    // A stale device is immediately represented as offline even before the
    // periodic cleanup has written that state to the database.
    let offline_before = now_unix().saturating_sub(
        i64::try_from(state.config.device_offline_after.as_secs()).unwrap_or(i64::MAX),
    );
    for device in &mut items {
        if device
            .last_seen_at
            .is_some_and(|last_seen| last_seen < offline_before)
        {
            device.online = false;
            device.streaming = false;
        }
    }
    Ok(Json(Page { items, next_cursor }))
}

pub async fn register(
    State(state): State<AppState>,
    auth: AuthContext,
    ApiJson(request): ApiJson<RegisterDeviceRequest>,
) -> Result<Response, AppError> {
    let mut id = match request.id {
        Some(id) => validate_uuid(&id, "id")?,
        None => Uuid::new_v4().to_string(),
    };
    let name = clean_label(&request.name, "name", 120)?;
    let platform = clean_label(&request.platform, "platform", 40)?;
    let device_role = match request.device_role.as_deref() {
        Some("host") => "host",
        Some("client") => "client",
        None if platform.to_ascii_lowercase().starts_with("windows") => "host",
        None if platform.to_ascii_lowercase().starts_with("mac") => "client",
        None => "unknown",
        _ => {
            return Err(AppError::Validation(
                "deviceRole must be host or client".into(),
            ));
        }
    };
    let os_version = optional_label(&request.os_version, "osVersion", 120)?;
    let gpu = optional_label(&request.gpu, "gpu", 240)?;
    if !compatible_client_version(&request.sanser_version) {
        return Err(AppError::Validation(format!(
            "sanserVersion must be compatible with {SANSER_VERSION}"
        )));
    }
    if request.protocol_version != PROTOCOL_VERSION {
        return Err(AppError::Conflict(format!(
            "protocolVersion {} is not compatible with server protocol {PROTOCOL_VERSION}",
            request.protocol_version
        )));
    }
    let codecs = normalize_codecs(request.codecs)?;
    let route_address = normalize_route(request.route_address)?;
    let computer_id = request
        .computer_id
        .as_deref()
        .map(|value| validate_uuid(value, "computerId"))
        .transpose()?;
    let mut transaction = state.pool.begin().await.map_err(AppError::from_db)?;
    if let Some(computer) = &computer_id {
        // Serialize concurrent role registrations for this account/installation.
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(format!("{}:{computer}", auth.user_id))
            .execute(&mut *transaction)
            .await
            .map_err(AppError::from_db)?;
    }
    let existing = sqlx::query("SELECT user_id, guest_grant_id FROM devices WHERE id = $1")
        .bind(&id)
        .fetch_optional(&mut *transaction)
        .await
        .map_err(AppError::from_db)?;
    let mut existing_owner = None;
    if let Some(row) = existing {
        let guest: Option<String> = row.try_get("guest_grant_id").map_err(AppError::from_db)?;
        if guest.is_some() {
            return Err(AppError::Conflict("device id is already registered".into()));
        }
        existing_owner = Some(
            row.try_get::<String, _>("user_id")
                .map_err(AppError::from_db)?,
        );
    }
    if existing_owner
        .as_deref()
        .is_some_and(|owner| owner != auth.user_id)
    {
        return Err(AppError::Conflict("device id is already registered".into()));
    }

    if let Some(computer) = &computer_id {
        if let Some(canonical_id) = sqlx::query_scalar::<_, String>(
            "SELECT id FROM devices WHERE user_id = $1 AND computer_id = $2 AND device_role = $3 AND guest_grant_id IS NULL",
        )
        .bind(&auth.user_id)
        .bind(computer)
        .bind(device_role)
        .fetch_optional(&mut *transaction)
        .await
        .map_err(AppError::from_db)?
        {
            id = canonical_id;
            existing_owner = Some(auth.user_id.clone());
        }
    }

    let now = now_unix();
    let codecs_json = serde_json::to_string(&codecs).map_err(|_| AppError::Internal)?;
    let created = existing_owner.is_none();
    if created {
        sqlx::query(
            "INSERT INTO devices \
             (id, user_id, name, platform, os_version, gpu, sanser_version, protocol_version, \
              online, streaming, pinned, route_address, network_quality, latency_ms, codecs_json, \
              native_transport, webrtc, audio, gamepad, last_seen_at, created_at, updated_at, device_role, cross_platform, computer_id) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, TRUE, FALSE, FALSE, $9, NULL, NULL, \
                     $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20)",
        )
        .bind(&id)
        .bind(&auth.user_id)
        .bind(&name)
        .bind(&platform)
        .bind(&os_version)
        .bind(&gpu)
        .bind(&request.sanser_version)
        .bind(i64::from(PROTOCOL_VERSION))
        .bind(&route_address)
        .bind(&codecs_json)
        .bind(request.native_transport)
        .bind(request.webrtc)
        .bind(request.audio)
        .bind(request.gamepad)
        .bind(now)
        .bind(now)
        .bind(now)
        .bind(device_role)
        .bind(request.cross_platform)
        .bind(&computer_id)
        .execute(&mut *transaction)
        .await
        .map_err(AppError::from_db)?;
    } else {
        sqlx::query(
            "UPDATE devices SET name = CASE WHEN name IN ('', 'Sanser Host', 'This Mac', 'This Windows PC', 'This computer') THEN $1 ELSE name END, platform = $2, os_version = $3, gpu = $4, \
             sanser_version = $5, protocol_version = $6, online = TRUE, route_address = $7, \
             codecs_json = $8, native_transport = $9, webrtc = $10, audio = $11, gamepad = $12, \
             last_seen_at = $13, updated_at = $14, device_role = $17, cross_platform = $18, computer_id = COALESCE(computer_id, $19) WHERE id = $15 AND user_id = $16",
        )
        .bind(&name)
        .bind(&platform)
        .bind(&os_version)
        .bind(&gpu)
        .bind(&request.sanser_version)
        .bind(i64::from(PROTOCOL_VERSION))
        .bind(&route_address)
        .bind(&codecs_json)
        .bind(request.native_transport)
        .bind(request.webrtc)
        .bind(request.audio)
        .bind(request.gamepad)
        .bind(now)
        .bind(now)
        .bind(&id)
        .bind(&auth.user_id)
        .bind(device_role)
        .bind(request.cross_platform)
        .bind(&computer_id)
        .execute(&mut *transaction)
        .await
        .map_err(AppError::from_db)?;
    }
    transaction.commit().await.map_err(AppError::from_db)?;
    let device = fetch_owned(&state, &auth.user_id, &id).await?;
    events::publish(
        &state,
        &auth.user_id,
        None,
        if created {
            "device.registered"
        } else {
            "device.updated"
        },
        serde_json::json!({"deviceId": id}),
    )
    .await?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        if created {
            "device.register"
        } else {
            "device.reregister"
        },
        Some("device"),
        Some(&device.id),
        serde_json::json!({"platform": platform}),
    )
    .await;
    let status = if created {
        StatusCode::CREATED
    } else {
        StatusCode::OK
    };
    Ok((status, Json(device)).into_response())
}

pub async fn heartbeat(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    ApiJson(request): ApiJson<HeartbeatRequest>,
) -> Result<Json<Device>, AppError> {
    let id = validate_uuid(&request.device_id, "deviceId")?;
    auth.require_device(&id)?;
    let route = normalize_route(request.route_address)?;
    let quality = request
        .network_quality
        .map(|value| normalize_quality(&value))
        .transpose()?;
    if request
        .latency_ms
        .is_some_and(|latency| !(0..=60_000).contains(&latency))
    {
        return Err(AppError::Validation(
            "latencyMs must be between 0 and 60000".into(),
        ));
    }
    let previous = fetch_session_device(&state, &auth.user_id, &id).await?;
    let now = now_unix();
    let updated = sqlx::query(
        "UPDATE devices SET online = TRUE, streaming = $1, \
         route_address = COALESCE($2, route_address), \
         network_quality = COALESCE($3, network_quality), \
         latency_ms = COALESCE($4, latency_ms), last_seen_at = $5, updated_at = $6 \
         WHERE id = $7 AND user_id = $8",
    )
    .bind(request.streaming)
    .bind(&route)
    .bind(&quality)
    .bind(request.latency_ms)
    .bind(now)
    .bind(now)
    .bind(&id)
    .bind(&auth.user_id)
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if updated.rows_affected() != 1 {
        return Err(AppError::NotFound);
    }
    if !previous.online || previous.streaming != request.streaming {
        events::publish(
            &state,
            &auth.user_id,
            None,
            "device.presence",
            serde_json::json!({
                "deviceId": id,
                "online": true,
                "streaming": request.streaming
            }),
        )
        .await?;
    }
    Ok(Json(
        fetch_session_device(&state, &auth.user_id, &id).await?,
    ))
}

pub async fn offline(
    State(state): State<AppState>,
    SessionAuth(auth): SessionAuth,
    ApiJson(request): ApiJson<OfflineRequest>,
) -> Result<Json<Device>, AppError> {
    let id = validate_uuid(&request.device_id, "deviceId")?;
    auth.require_device(&id)?;
    let mut device = fetch_session_device(&state, &auth.user_id, &id).await?;
    let changed = device.online || device.streaming;
    let now = now_unix();
    let mut transaction = state.pool.begin().await.map_err(AppError::from_db)?;
    sqlx::query(
        "UPDATE devices SET streaming = FALSE, updated_at = $1 WHERE user_id = $2 AND id IN (\
         SELECT host_device_id FROM connection_sessions WHERE user_id = $3 \
         AND state IN ('pending', 'accepted') \
         AND (requester_device_id = $4 OR host_device_id = $5))",
    )
    .bind(now)
    .bind(&auth.user_id)
    .bind(&auth.user_id)
    .bind(&id)
    .bind(&id)
    .execute(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    let ended_sessions = sqlx::query_scalar::<_, String>(
        "UPDATE connection_sessions SET state = 'disconnected', ended_at = $1, updated_at = $1, \
         disconnect_reason = 'device_offline' WHERE user_id = $2 AND state IN ('pending', 'accepted') \
         AND (requester_device_id = $3 OR host_device_id = $4) RETURNING id",
    )
    .bind(now)
    .bind(&auth.user_id)
    .bind(&id)
    .bind(&id)
    .fetch_all(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    let updated = sqlx::query(
        "UPDATE devices SET online = FALSE, streaming = FALSE, last_seen_at = $1, updated_at = $1 \
         WHERE id = $2 AND user_id = $3",
    )
    .bind(now)
    .bind(&id)
    .bind(&auth.user_id)
    .execute(&mut *transaction)
    .await
    .map_err(AppError::from_db)?;
    if updated.rows_affected() != 1 {
        return Err(AppError::NotFound);
    }
    transaction.commit().await.map_err(AppError::from_db)?;
    device.online = false;
    device.streaming = false;
    device.last_seen_at = Some(now);
    device.updated_at = now;
    if changed {
        events::publish(
            &state,
            &auth.user_id,
            None,
            "device.presence",
            serde_json::json!({
                "deviceId": id,
                "online": false,
                "streaming": false
            }),
        )
        .await?;
    }
    for session_id in ended_sessions {
        events::publish(
            &state,
            &auth.user_id,
            Some(&session_id),
            "session.disconnected",
            serde_json::json!({
                "sessionId": session_id,
                "reason": "device_offline"
            }),
        )
        .await?;
    }
    audit(
        &state.pool,
        Some(&auth.user_id),
        "device.offline",
        Some("device"),
        Some(&id),
        serde_json::json!({}),
    )
    .await;
    Ok(Json(device))
}

pub async fn update(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(id): Path<String>,
    ApiJson(request): ApiJson<UpdateDeviceRequest>,
) -> Result<Json<Device>, AppError> {
    let id = validate_uuid(&id, "id")?;
    if request.name.is_none() && request.pinned.is_none() {
        return Err(AppError::Validation(
            "at least one of name or pinned is required".into(),
        ));
    }
    let current = fetch_owned(&state, &auth.user_id, &id).await?;
    let name = request
        .name
        .map(|name| clean_label(&name, "name", 120))
        .transpose()?
        .unwrap_or(current.name);
    let pinned = request.pinned.unwrap_or(current.pinned);
    sqlx::query(
        "UPDATE devices SET name = $1, pinned = $2, updated_at = $3 WHERE id = $4 AND user_id = $5",
    )
    .bind(name)
    .bind(pinned)
    .bind(now_unix())
    .bind(&id)
    .bind(&auth.user_id)
    .execute(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    events::publish(
        &state,
        &auth.user_id,
        None,
        "device.updated",
        serde_json::json!({"deviceId": id}),
    )
    .await?;
    Ok(Json(fetch_owned(&state, &auth.user_id, &id).await?))
}

pub async fn remove(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(id): Path<String>,
) -> Result<StatusCode, AppError> {
    let id = validate_uuid(&id, "id")?;
    fetch_owned(&state, &auth.user_id, &id).await?;
    let active = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM connection_sessions WHERE user_id = $1 \
         AND (requester_device_id = $2 OR host_device_id = $3) \
         AND state IN ('pending', 'accepted')",
    )
    .bind(&auth.user_id)
    .bind(&id)
    .bind(&id)
    .fetch_one(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if active > 0 {
        return Err(AppError::Conflict(
            "disconnect active sessions before deleting this device".into(),
        ));
    }
    // Deleting the computer would also delete its exam seat and violations:
    // the supervisor would see the student vanish and a restart would unlock it.
    let in_exam = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM exam_members m JOIN exam_rooms r ON r.id = m.room_id \
         WHERE m.device_id = $1 AND m.user_id = $2 AND m.state <> 'removed' \
         AND r.state = 'open' AND r.expires_at > $3",
    )
    .bind(&id)
    .bind(&auth.user_id)
    .bind(now_unix())
    .fetch_one(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if in_exam > 0 {
        return Err(AppError::Conflict(
            "this computer is taking an exam; it can be deleted after the exam ends".into(),
        ));
    }
    sqlx::query("DELETE FROM devices WHERE id = $1 AND user_id = $2")
        .bind(&id)
        .bind(&auth.user_id)
        .execute(&state.pool)
        .await
        .map_err(AppError::from_db)?;
    events::publish(
        &state,
        &auth.user_id,
        None,
        "device.removed",
        serde_json::json!({"deviceId": id}),
    )
    .await?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "device.remove",
        Some("device"),
        Some(&id),
        serde_json::json!({}),
    )
    .await;
    Ok(StatusCode::NO_CONTENT)
}

/// An account device. Guest devices are invisible here, so no account-scoped
/// device, sharing or session-creation path can act on them.
/// SQL for every device record of the same computers as the given ids.
/// Sanser registers one computer twice (a host record it is reached at and a
/// client record it connects from, sharing `computer_id`); being busy is a
/// property of the computer, so A → B → C chains cannot form through B's
/// other record. `user` and `ids` are placeholders such as `$1` and `$2`
/// (`ids` a text array).
pub(crate) fn same_computers(user: &str, ids: &str) -> String {
    format!(
        "SELECT d.id FROM devices d WHERE d.user_id = {user} AND (d.id = ANY({ids}) \
         OR d.computer_id IN (SELECT c.computer_id FROM devices c WHERE c.user_id = {user} \
         AND c.id = ANY({ids}) AND c.computer_id IS NOT NULL))"
    )
}

/// Locks the device records of these computers (in id order, so two
/// requests never wait on each other) and says whether any of them is in a
/// remote session, hosts a sharing group or holds a sharing seat. A friend
/// connection lives in the other account, so it is found through the grant
/// that names this computer's own client record.
pub(crate) async fn computers_busy(
    transaction: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    user_id: &str,
    ids: &[&str],
    include_sharing_seats: bool,
) -> Result<bool, AppError> {
    let ids: Vec<String> = ids.iter().map(|id| (*id).to_owned()).collect();
    let records = same_computers("$1", "$2");
    sqlx::query(&format!(
        "SELECT id FROM devices WHERE id IN ({records}) ORDER BY id FOR NO KEY UPDATE"
    ))
    .bind(user_id)
    .bind(&ids)
    .execute(&mut **transaction)
    .await
    .map_err(AppError::from_db)?;
    let seats = if include_sharing_seats {
        format!(
            " OR EXISTS(SELECT 1 FROM sharing_members WHERE viewer_device_id IN ({records}) AND state IN ('invited','accepted'))"
        )
    } else {
        String::new()
    };
    sqlx::query_scalar::<_, bool>(&format!(
        "SELECT EXISTS(SELECT 1 FROM connection_sessions WHERE user_id = $1 AND state IN ('pending','accepted') \
         AND (requester_device_id IN ({records}) OR host_device_id IN ({records}))) \
         OR EXISTS(SELECT 1 FROM sharing_groups WHERE host_device_id IN ({records}) AND state IN ('preparing','active')) \
         OR EXISTS(SELECT 1 FROM guest_access_grants g JOIN connection_sessions s ON s.id = g.session_id \
            WHERE g.friend_device_id IN ({records}) AND s.state IN ('pending','accepted')){seats}"
    ))
    .bind(user_id)
    .bind(&ids)
    .fetch_one(&mut **transaction)
    .await
    .map_err(AppError::from_db)
}

pub(crate) async fn fetch_owned(
    state: &AppState,
    user_id: &str,
    id: &str,
) -> Result<Device, AppError> {
    let row = sqlx::query(
        "SELECT * FROM devices WHERE id = $1 AND user_id = $2 AND guest_grant_id IS NULL",
    )
    .bind(id)
    .bind(user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    row_to_device(row)
}

/// Any device that can take part in an existing connection session,
/// including the temporary guest device of a support session.
pub(crate) async fn fetch_session_device(
    state: &AppState,
    user_id: &str,
    id: &str,
) -> Result<Device, AppError> {
    let row = sqlx::query("SELECT * FROM devices WHERE id = $1 AND user_id = $2")
        .bind(id)
        .bind(user_id)
        .fetch_optional(&state.pool)
        .await
        .map_err(AppError::from_db)?
        .ok_or(AppError::NotFound)?;
    row_to_device(row)
}

fn row_to_device(row: sqlx::postgres::PgRow) -> Result<Device, AppError> {
    let codecs_json: String = row.try_get("codecs_json").map_err(AppError::from_db)?;
    let codecs = serde_json::from_str(&codecs_json).map_err(|error| {
        tracing::error!(error = %error, "stored device codecs contain invalid JSON");
        AppError::Internal
    })?;
    Ok(Device {
        id: row.try_get("id").map_err(AppError::from_db)?,
        computer_id: row.try_get("computer_id").map_err(AppError::from_db)?,
        name: row.try_get("name").map_err(AppError::from_db)?,
        platform: row.try_get("platform").map_err(AppError::from_db)?,
        device_role: row.try_get("device_role").map_err(AppError::from_db)?,
        cross_platform: row.try_get("cross_platform").map_err(AppError::from_db)?,
        os_version: row.try_get("os_version").map_err(AppError::from_db)?,
        gpu: row.try_get("gpu").map_err(AppError::from_db)?,
        sanser_version: row.try_get("sanser_version").map_err(AppError::from_db)?,
        protocol_version: row.try_get("protocol_version").map_err(AppError::from_db)?,
        online: row.try_get("online").map_err(AppError::from_db)?,
        streaming: row.try_get("streaming").map_err(AppError::from_db)?,
        pinned: row.try_get("pinned").map_err(AppError::from_db)?,
        route_address: row.try_get("route_address").map_err(AppError::from_db)?,
        network_quality: row.try_get("network_quality").map_err(AppError::from_db)?,
        latency_ms: row.try_get("latency_ms").map_err(AppError::from_db)?,
        codecs,
        native_transport: row.try_get("native_transport").map_err(AppError::from_db)?,
        webrtc: row.try_get("webrtc").map_err(AppError::from_db)?,
        audio: row.try_get("audio").map_err(AppError::from_db)?,
        gamepad: row.try_get("gamepad").map_err(AppError::from_db)?,
        last_seen_at: row.try_get("last_seen_at").map_err(AppError::from_db)?,
        wake_on_lan: super::wake::parse_stored(
            row.try_get("wake_on_lan_json").map_err(AppError::from_db)?,
        ),
        created_at: row.try_get("created_at").map_err(AppError::from_db)?,
        updated_at: row.try_get("updated_at").map_err(AppError::from_db)?,
    })
}

pub(crate) fn normalize_codecs(values: Vec<String>) -> Result<Vec<String>, AppError> {
    let mut codecs = BTreeSet::new();
    for value in values {
        let codec = value.trim().to_ascii_lowercase();
        if !matches!(codec.as_str(), "auto" | "h264" | "hevc") {
            return Err(AppError::Validation(format!(
                "unsupported video codec: {value}"
            )));
        }
        codecs.insert(codec);
    }
    if codecs.is_empty() {
        return Err(AppError::Validation(
            "codecs must contain at least one codec".into(),
        ));
    }
    Ok(codecs.into_iter().collect())
}

pub(crate) fn normalize_route(value: Option<String>) -> Result<Option<String>, AppError> {
    value
        .map(|value| {
            value
                .trim()
                .parse::<IpAddr>()
                .map(|address| address.to_string())
                .map_err(|_| AppError::Validation("routeAddress must be an IP address".into()))
        })
        .transpose()
}

fn normalize_quality(value: &str) -> Result<String, AppError> {
    let value = value.trim().to_ascii_lowercase();
    if matches!(
        value.as_str(),
        "excellent" | "good" | "fair" | "poor" | "unknown"
    ) {
        Ok(value)
    } else {
        Err(AppError::Validation(
            "networkQuality must be excellent, good, fair, poor, or unknown".into(),
        ))
    }
}

pub(crate) fn optional_label(
    value: &str,
    field: &str,
    max_length: usize,
) -> Result<String, AppError> {
    if value.trim().is_empty() {
        Ok(String::new())
    } else {
        clean_label(value, field, max_length)
    }
}

fn validate_uuid(value: &str, field: &str) -> Result<String, AppError> {
    Uuid::parse_str(value.trim())
        .map(|id| id.to_string())
        .map_err(|_| AppError::Validation(format!("{field} must be a UUID")))
}

fn encode_cursor(device: &Device) -> Result<String, AppError> {
    let payload = serde_json::to_vec(&DeviceCursor {
        updated_at: device.updated_at,
        id: device.id.clone(),
    })
    .map_err(|_| AppError::Internal)?;
    Ok(URL_SAFE_NO_PAD.encode(payload))
}

fn decode_cursor(value: &str) -> Result<DeviceCursor, AppError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(value)
        .map_err(|_| AppError::Validation("cursor is invalid".into()))?;
    if bytes.len() > 256 {
        return Err(AppError::Validation("cursor is invalid".into()));
    }
    serde_json::from_slice(&bytes).map_err(|_| AppError::Validation("cursor is invalid".into()))
}

fn default_version() -> String {
    SANSER_VERSION.into()
}

const fn default_protocol_version() -> u8 {
    PROTOCOL_VERSION
}

fn default_codecs() -> Vec<String> {
    vec!["auto".into(), "h264".into(), "hevc".into()]
}

const fn default_true() -> bool {
    true
}

// Product minor releases can share protocol v2. Keep 2.1 desktops registered
// during the 2.2 rollout; capabilities and session-level feature gates still
// decide what each peer can use. Future minor/major clients remain unverified.
pub(crate) fn compatible_client_version(value: &str) -> bool {
    fn parts(value: &str) -> Option<[u32; 3]> {
        if value.len() > 32 {
            return None;
        }
        let mut segments = value.split('.');
        let mut result = [0; 3];
        for field in &mut result {
            let text = segments.next()?;
            if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
                return None;
            }
            *field = text.parse().ok()?;
        }
        segments.next().is_none().then_some(result)
    }
    let (Some(client), Some(server)) = (parts(value), parts(SANSER_VERSION)) else {
        return false;
    };
    client[0] == server[0] && (1..=server[1]).contains(&client[1])
}

#[cfg(test)]
mod version_tests {
    use super::compatible_client_version;

    #[test]
    fn minor_release_rollout_keeps_supported_old_clients_and_rejects_unverified_versions() {
        for value in [
            "2.1.21", "2.1.22", "2.2.1", "2.2.999", "2.3.0", "2.3.1", "2.3.2", "2.3.47", "2.4.0",
        ] {
            assert!(compatible_client_version(value), "{value}");
        }
        for value in [
            "",
            "2.0.8",
            "2.5.0",
            "3.2.1",
            "2.2",
            "2.2.x",
            "2.2.1-beta",
            "2.2.1.0",
            "+2.2.1",
            "2.2.99999999999999999999999999999999",
        ] {
            assert!(!compatible_client_version(value), "{value}");
        }
    }
}
