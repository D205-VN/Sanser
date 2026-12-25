//! Friends: connecting to a computer of another account. See docs/friends.md.
//!
//! Two accounts become friends when one enters the other's friend code and
//! the other accepts. An owner then shares chosen host computers with a
//! friend, view-only or with control. A friend connection is built like a
//! guest one (a temporary device and a scoped token inside the host account),
//! so every session, signaling and relay check stays inside one account. The
//! host still accepts each request, and nothing else of the account is
//! visible to the friend.

use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use rand::{Rng, rngs::OsRng};
use sanser_core::NetworkMode;
use serde::{Deserialize, Serialize};
use sqlx::{Postgres, Row, Transaction};
use uuid::Uuid;

use crate::{
    auth::{AuthContext, audit},
    error::{ApiJson, AppError},
    events,
    models::{SessionAccess, SharedRegion},
    routes::{devices, guest, sessions},
    state::AppState,
    time::now_unix,
};

const CODE_LENGTH: usize = 8;
const CODE_ALPHABET: &[u8; 32] = b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
pub const MAX_FRIENDS: i64 = 200;
/// A friend session lasts longer than a support session, but still ends.
pub const FRIEND_TOKEN_TTL_SECONDS: i64 = 12 * 60 * 60;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FriendsOverview {
    /// Formatted as two groups of four, e.g. `ABCD-2345`.
    code: String,
    friends: Vec<Friend>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Friend {
    id: String,
    name: String,
    /// `accepted`, `incoming` (they asked you) or `outgoing` (you asked them).
    state: &'static str,
    created_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    accepted_at: Option<i64>,
    /// Your computers this friend may connect to.
    shared: Vec<SharedComputer>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedComputer {
    host_device_id: String,
    allow_control: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    shared_region: Option<SharedRegion>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FriendComputer {
    id: String,
    name: String,
    platform: String,
    online: bool,
    allow_control: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    shared_region: Option<SharedRegion>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddFriendRequest {
    code: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetAccessRequest {
    host_device_id: String,
    shared: bool,
    #[serde(default)]
    allow_control: bool,
    #[serde(default)]
    shared_region: Option<SharedRegion>,
}

pub fn clean_shared_region(region: Option<SharedRegion>) -> Result<Option<SharedRegion>, AppError> {
    let Some(region) = region else {
        return Ok(None);
    };
    if region.width < 500
        || region.height < 500
        || u32::from(region.x) + u32::from(region.width) > 10_000
        || u32::from(region.y) + u32::from(region.height) > 10_000
    {
        return Err(AppError::Validation(
            "sharedRegion must stay within 0..10000 and be at least 5% of the screen".into(),
        ));
    }
    if region.x == 0 && region.y == 0 && region.width == 10_000 && region.height == 10_000 {
        return Ok(None);
    }
    let label = region
        .label
        .map(|text| {
            text.chars()
                .filter(|c| !c.is_control())
                .take(80)
                .collect::<String>()
                .trim()
                .to_owned()
        })
        .filter(|text| !text.is_empty());
    Ok(Some(SharedRegion {
        x: region.x,
        y: region.y,
        width: region.width,
        height: region.height,
        label,
    }))
}

fn parse_region(raw: Option<String>) -> Option<SharedRegion> {
    raw.and_then(|value| serde_json::from_str(&value).ok())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ConnectRequest {
    host_device_id: String,
    requester_device_id: String,
    #[serde(default)]
    network_mode: NetworkMode,
}

pub async fn overview(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<Json<FriendsOverview>, AppError> {
    let code = ensure_code(&state, &auth.user_id).await?;
    Ok(Json(FriendsOverview {
        code: format_code(&code),
        friends: list(&state, &auth.user_id).await?,
    }))
}

/// Replaces the friend code, e.g. after it was posted somewhere public.
/// Existing friends are kept.
pub async fn new_code(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<Json<FriendsOverview>, AppError> {
    sqlx::query("UPDATE users SET friend_code = NULL WHERE id = $1")
        .bind(&auth.user_id)
        .execute(&state.pool)
        .await
        .map_err(AppError::from_db)?;
    overview(State(state), auth).await
}

pub async fn add(
    State(state): State<AppState>,
    auth: AuthContext,
    ApiJson(request): ApiJson<AddFriendRequest>,
) -> Result<Response, AppError> {
    if !state.friend_add_limiter.check(auth.user_id.clone()).await {
        return Err(AppError::RateLimited);
    }
    let code = normalize_code(&request.code)
        .ok_or_else(|| AppError::Validation("enter the 8-character friend code".into()))?;
    let other = sqlx::query_scalar::<_, String>("SELECT id FROM users WHERE friend_code = $1")
        .bind(&code)
        .fetch_optional(&state.pool)
        .await
        .map_err(AppError::from_db)?
        .ok_or_else(|| AppError::Validation("no account uses this friend code".into()))?;
    if other == auth.user_id {
        return Err(AppError::Validation("this is your own friend code".into()));
    }
    let count = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM friendships WHERE requester_user_id = $1 OR addressee_user_id = $1",
    )
    .bind(&auth.user_id)
    .fetch_one(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if count >= MAX_FRIENDS {
        return Err(AppError::Conflict(format!(
            "you can have at most {MAX_FRIENDS} friends and requests"
        )));
    }
    let now = now_unix();
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    let existing = sqlx::query(
        "SELECT id, state, requester_user_id FROM friendships \
         WHERE (requester_user_id = $1 AND addressee_user_id = $2) \
            OR (requester_user_id = $2 AND addressee_user_id = $1) FOR UPDATE",
    )
    .bind(&auth.user_id)
    .bind(&other)
    .fetch_optional(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    let id = match existing {
        Some(row) => {
            let id: String = row.try_get("id").map_err(AppError::from_db)?;
            let current: String = row.try_get("state").map_err(AppError::from_db)?;
            let requester: String = row
                .try_get("requester_user_id")
                .map_err(AppError::from_db)?;
            if current == "accepted" {
                return Err(AppError::Conflict("you are already friends".into()));
            }
            if requester == auth.user_id {
                return Err(AppError::Conflict(
                    "your request is waiting for an answer".into(),
                ));
            }
            // They already asked you: entering their code answers yes.
            sqlx::query(
                "UPDATE friendships SET state = 'accepted', accepted_at = $1, updated_at = $1 WHERE id = $2",
            )
            .bind(now)
            .bind(&id)
            .execute(&mut *tx)
            .await
            .map_err(AppError::from_db)?;
            id
        }
        None => {
            let id = Uuid::new_v4().to_string();
            let inserted = sqlx::query(
                "INSERT INTO friendships (id, requester_user_id, addressee_user_id, state, created_at, updated_at) \
                 VALUES ($1, $2, $3, 'pending', $4, $4) ON CONFLICT DO NOTHING",
            )
            .bind(&id)
            .bind(&auth.user_id)
            .bind(&other)
            .bind(now)
            .execute(&mut *tx)
            .await
            .map_err(AppError::from_db)?;
            if inserted.rows_affected() != 1 {
                return Err(AppError::Conflict(
                    "a request between you was just created; refresh the list".into(),
                ));
            }
            id
        }
    };
    tx.commit().await.map_err(AppError::from_db)?;
    notify(&state, &[&auth.user_id, &other]).await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "friend.add",
        Some("friendship"),
        Some(&id),
        serde_json::json!({}),
    )
    .await;
    let friend = list(&state, &auth.user_id)
        .await?
        .into_iter()
        .find(|friend| friend.id == id)
        .ok_or(AppError::NotFound)?;
    Ok((StatusCode::CREATED, Json(friend)).into_response())
}

pub async fn accept(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
) -> Result<Json<Friend>, AppError> {
    let id = sessions::validate_uuid(&value, "id")?;
    let now = now_unix();
    let other = sqlx::query_scalar::<_, String>(
        "UPDATE friendships SET state = 'accepted', accepted_at = $1, updated_at = $1 \
         WHERE id = $2 AND addressee_user_id = $3 AND state = 'pending' RETURNING requester_user_id",
    )
    .bind(now)
    .bind(&id)
    .bind(&auth.user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    notify(&state, &[&auth.user_id, &other]).await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "friend.accept",
        Some("friendship"),
        Some(&id),
        serde_json::json!({}),
    )
    .await;
    list(&state, &auth.user_id)
        .await?
        .into_iter()
        .find(|friend| friend.id == id)
        .map(Json)
        .ok_or(AppError::NotFound)
}

/// Declines, cancels or ends a friendship. Shared computers are unshared both
/// ways and any connection between the two accounts ends at once.
pub async fn remove(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
) -> Result<StatusCode, AppError> {
    let id = sessions::validate_uuid(&value, "id")?;
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    let other = sqlx::query_scalar::<_, String>(
        "DELETE FROM friendships WHERE id = $1 AND (requester_user_id = $2 OR addressee_user_id = $2) \
         RETURNING CASE WHEN requester_user_id = $2 THEN addressee_user_id ELSE requester_user_id END",
    )
    .bind(&id)
    .bind(&auth.user_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    sqlx::query(
        "DELETE FROM friend_device_access WHERE (owner_user_id = $1 AND friend_user_id = $2) \
            OR (owner_user_id = $2 AND friend_user_id = $1)",
    )
    .bind(&auth.user_id)
    .bind(&other)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    tx.commit().await.map_err(AppError::from_db)?;
    end_friend_sessions(&state, &auth.user_id, &other, None).await?;
    end_friend_sessions(&state, &other, &auth.user_id, None).await?;
    notify(&state, &[&auth.user_id, &other]).await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "friend.remove",
        Some("friendship"),
        Some(&id),
        serde_json::json!({}),
    )
    .await;
    Ok(StatusCode::NO_CONTENT)
}

/// The computers this friend shares with you.
pub async fn computers(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
) -> Result<Json<Vec<FriendComputer>>, AppError> {
    let id = sessions::validate_uuid(&value, "id")?;
    let other = accepted_friend(&state, &auth.user_id, &id).await?;
    let rows = sqlx::query(
        "SELECT d.id, a.allow_control, a.region_json FROM friend_device_access a \
         JOIN devices d ON d.id = a.host_device_id AND d.user_id = a.owner_user_id \
         WHERE a.owner_user_id = $1 AND a.friend_user_id = $2 AND d.guest_grant_id IS NULL \
         ORDER BY lower(d.name), d.id",
    )
    .bind(&other)
    .bind(&auth.user_id)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    let mut items = Vec::with_capacity(rows.len());
    for row in rows {
        let device_id: String = row.try_get("id").map_err(AppError::from_db)?;
        let Ok(device) = devices::fetch_owned(&state, &other, &device_id).await else {
            continue;
        };
        items.push(FriendComputer {
            online: sessions::ensure_device_online(&state, &device).is_ok(),
            id: device.id,
            name: device.name,
            platform: device.platform,
            allow_control: row.try_get("allow_control").map_err(AppError::from_db)?,
            shared_region: parse_region(row.try_get("region_json").map_err(AppError::from_db)?),
        });
    }
    Ok(Json(items))
}

/// Shares one of your host computers with a friend, changes what they may do
/// on it, or stops sharing it. Taking a permission away ends their
/// connection to that computer.
pub async fn set_access(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<SetAccessRequest>,
) -> Result<Json<Friend>, AppError> {
    let id = sessions::validate_uuid(&value, "id")?;
    let host_id = sessions::validate_uuid(&request.host_device_id, "hostDeviceId")?;
    let other = accepted_friend(&state, &auth.user_id, &id).await?;
    let host = devices::fetch_owned(&state, &auth.user_id, &host_id).await?;
    if host.device_role != "host" {
        return Err(AppError::Validation(
            "only a computer that can be connected to can be shared".into(),
        ));
    }
    let region = if request.shared {
        clean_shared_region(request.shared_region)?
    } else {
        None
    };
    let region_json = region
        .as_ref()
        .map(serde_json::to_string)
        .transpose()
        .map_err(|_| AppError::Internal)?;
    let now = now_unix();
    let previous = sqlx::query_as::<_, (bool, Option<String>)>(
        "SELECT allow_control, region_json FROM friend_device_access WHERE host_device_id = $1 AND friend_user_id = $2 AND owner_user_id = $3",
    )
    .bind(&host_id)
    .bind(&other)
    .bind(&auth.user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    if request.shared {
        sqlx::query(
            "INSERT INTO friend_device_access (owner_user_id, host_device_id, friend_user_id, allow_control, region_json, created_at, updated_at) \
             VALUES ($1, $2, $3, $4, $5, $6, $6) \
             ON CONFLICT (host_device_id, friend_user_id) DO UPDATE SET allow_control = EXCLUDED.allow_control, region_json = EXCLUDED.region_json, updated_at = EXCLUDED.updated_at",
        )
        .bind(&auth.user_id)
        .bind(&host_id)
        .bind(&other)
        .bind(request.allow_control)
        .bind(&region_json)
        .bind(now)
        .execute(&state.pool)
        .await
        .map_err(AppError::from_db)?;
    } else {
        sqlx::query(
            "DELETE FROM friend_device_access WHERE host_device_id = $1 AND friend_user_id = $2 AND owner_user_id = $3",
        )
        .bind(&host_id)
        .bind(&other)
        .bind(&auth.user_id)
        .execute(&state.pool)
        .await
        .map_err(AppError::from_db)?;
    }
    let reduced = previous.as_ref().is_some_and(|(old_control, old_region)| {
        !request.shared || (*old_control && !request.allow_control) || old_region != &region_json
    });
    if reduced {
        end_friend_sessions(&state, &auth.user_id, &other, Some(&host_id)).await?;
    }
    notify(&state, &[&auth.user_id, &other]).await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "friend.access",
        Some("device"),
        Some(&host_id),
        serde_json::json!({"shared": request.shared, "allowControl": request.allow_control}),
    )
    .await;
    list(&state, &auth.user_id)
        .await?
        .into_iter()
        .find(|friend| friend.id == id)
        .map(Json)
        .ok_or(AppError::NotFound)
}

/// Asks to connect to a computer a friend shares with you. The answer is a
/// token scoped to that one session, used like a guest token.
pub async fn connect(
    State(state): State<AppState>,
    auth: AuthContext,
    ApiJson(request): ApiJson<ConnectRequest>,
) -> Result<Response, AppError> {
    let host_id = sessions::validate_uuid(&request.host_device_id, "hostDeviceId")?;
    let requester_id = sessions::validate_uuid(&request.requester_device_id, "requesterDeviceId")?;
    let access = sqlx::query(
        "SELECT a.owner_user_id, a.allow_control, a.region_json FROM friend_device_access a \
         JOIN friendships f ON f.state = 'accepted' AND ( \
              (f.requester_user_id = a.owner_user_id AND f.addressee_user_id = a.friend_user_id) \
           OR (f.addressee_user_id = a.owner_user_id AND f.requester_user_id = a.friend_user_id)) \
         WHERE a.host_device_id = $1 AND a.friend_user_id = $2",
    )
    .bind(&host_id)
    .bind(&auth.user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    let owner: String = access.try_get("owner_user_id").map_err(AppError::from_db)?;
    let allow_control: bool = access.try_get("allow_control").map_err(AppError::from_db)?;
    let region_json: Option<String> = access.try_get("region_json").map_err(AppError::from_db)?;
    let requester = devices::fetch_owned(&state, &auth.user_id, &requester_id).await?;
    if requester.device_role != "client" {
        return Err(AppError::Validation(
            "requesterDeviceId must be this computer's client record".into(),
        ));
    }
    sessions::ensure_device_online(&state, &requester)?;
    let host = devices::fetch_owned(&state, &owner, &host_id).await?;
    sessions::ensure_device_online(&state, &host)
        .map_err(|_| AppError::Conflict("Your friend's computer is offline.".into()))?;
    if !sessions::supports_view_only(&host.sanser_version) {
        return Err(AppError::Conflict(
            "Your friend's computer needs a newer Sanser version.".into(),
        ));
    }
    sessions::native_wire_protocol(&host, &requester)?;
    sessions::select_transport(None, request.network_mode, &host, &requester)?;
    let display_name =
        sqlx::query_scalar::<_, String>("SELECT display_name FROM users WHERE id = $1")
            .bind(&auth.user_id)
            .fetch_one(&state.pool)
            .await
            .map_err(AppError::from_db)?;
    let name: String = display_name.trim().chars().take(60).collect();
    let name = if name.is_empty() {
        "Friend".to_owned()
    } else {
        name
    };

    let now = now_unix();
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    // Both computers' records in one id-ordered lock, so A → B and B → A at
    // the same moment cannot wait on each other.
    let host_records = devices::same_computers("$1", "$2");
    let requester_records = devices::same_computers("$3", "$4");
    sqlx::query(&format!(
        "SELECT id FROM devices WHERE id IN ({host_records}) OR id IN ({requester_records}) \
         ORDER BY id FOR NO KEY UPDATE"
    ))
    .bind(&owner)
    .bind(vec![host_id.clone()])
    .bind(&auth.user_id)
    .bind(vec![requester_id.clone()])
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if devices::computers_busy(&mut tx, &owner, &[&host_id], true).await? {
        return Err(AppError::Conflict(
            "Your friend's computer is busy with another session. Try again when it is free."
                .into(),
        ));
    }
    if devices::computers_busy(&mut tx, &auth.user_id, &[&requester_id], true).await? {
        return Err(AppError::Conflict(
            "This computer already has an active session.".into(),
        ));
    }
    let still_shared = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT 1 FROM friend_device_access WHERE host_device_id = $1 AND friend_user_id = $2 AND owner_user_id = $3)",
    )
    .bind(&host_id)
    .bind(&auth.user_id)
    .bind(&owner)
    .fetch_one(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if !still_shared {
        return Err(AppError::NotFound);
    }

    let grant_id = Uuid::new_v4().to_string();
    let device_id = Uuid::new_v4().to_string();
    let session_id = Uuid::new_v4().to_string();
    sqlx::query(
        "INSERT INTO guest_access_grants \
         (id, user_id, host_device_id, code_digest, password_hash, failed_attempts, created_at, expires_at, \
          redeemed_at, session_id, guest_device_id, guest_name, friend_user_id, friend_device_id) \
         VALUES ($1, $2, $3, NULL, NULL, 0, $4, $5, $4, $6, $7, $8, $9, $10)",
    )
    .bind(&grant_id)
    .bind(&owner)
    .bind(&host_id)
    .bind(now)
    .bind(now + FRIEND_TOKEN_TTL_SECONDS)
    .bind(&session_id)
    .bind(&device_id)
    .bind(&name)
    .bind(&auth.user_id)
    .bind(&requester_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    // The temporary device copies what the friend's own client reported.
    let copied = sqlx::query(
        "INSERT INTO devices \
         (id, user_id, name, platform, os_version, gpu, sanser_version, protocol_version, \
          online, streaming, pinned, route_address, network_quality, latency_ms, codecs_json, \
          native_transport, webrtc, audio, gamepad, last_seen_at, created_at, updated_at, \
          device_role, cross_platform, computer_id, guest_grant_id) \
         SELECT $1, $2, $3, platform, os_version, 'Not reported', sanser_version, protocol_version, \
                TRUE, FALSE, FALSE, route_address, NULL, NULL, codecs_json, \
                native_transport, webrtc, audio, gamepad, $4, $4, $4, \
                'client', cross_platform, NULL, $5 \
         FROM devices WHERE id = $6 AND user_id = $7",
    )
    .bind(&device_id)
    .bind(&owner)
    .bind(format!("{name} (friend)"))
    .bind(now)
    .bind(&grant_id)
    .bind(&requester_id)
    .bind(&auth.user_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if copied.rows_affected() != 1 {
        return Err(AppError::Conflict(
            "this computer changed while the request was being created".into(),
        ));
    }
    let access_mode = if allow_control {
        SessionAccess::Control
    } else {
        SessionAccess::ViewOnly
    };
    sqlx::query(
        "INSERT INTO connection_sessions \
         (id, user_id, requester_device_id, host_device_id, state, network_mode, quality_profile, \
          requested_codec, selected_transport, created_at, updated_at, accepted_at, ended_at, \
          disconnect_reason, access_mode, guest_grant_id, guest_name, friend, shared_region_json) \
         VALUES ($1, $2, $3, $4, 'pending', $5, 'auto', 'auto', NULL, $6, $6, NULL, NULL, NULL, \
                 $7, $8, $9, TRUE, $10)",
    )
    .bind(&session_id)
    .bind(&owner)
    .bind(&device_id)
    .bind(&host_id)
    .bind(sessions::network_mode_str(request.network_mode))
    .bind(now)
    .bind(access_mode.as_str())
    .bind(&grant_id)
    .bind(&name)
    .bind(&region_json)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    let (access_token, access_expires_at) = guest::issue_scoped_token(
        &mut tx,
        &owner,
        &grant_id,
        &format!("{name} (friend)"),
        &requester.platform,
        now,
        FRIEND_TOKEN_TTL_SECONDS,
    )
    .await?;
    tx.commit().await.map_err(AppError::from_db)?;

    let session = sessions::fetch_owned(&state, &owner, &session_id).await?;
    events::publish(
        &state,
        &owner,
        Some(&session_id),
        "session.requested",
        serde_json::json!({
            "sessionId": session_id,
            "requesterDeviceId": device_id,
            "hostDeviceId": host_id,
            "guest": true,
            "friend": true
        }),
    )
    .await?;
    audit(
        &state.pool,
        Some(&owner),
        "friend.session.requested",
        Some("connection_session"),
        Some(&session_id),
        serde_json::json!({"hostDeviceId": host_id}),
    )
    .await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "friend.connect",
        Some("connection_session"),
        Some(&session_id),
        serde_json::json!({"requesterDeviceId": requester_id}),
    )
    .await;
    Ok((
        StatusCode::CREATED,
        Json(guest::RedeemResponse {
            token_type: "Bearer",
            access_token,
            access_expires_at,
            device_id,
            host_name: host.name,
            session,
        }),
    )
        .into_response())
}

/// Ends the friend's open connections to `owner`'s computers (one computer
/// when `host_id` is given). The friend's token stops working with them.
pub(crate) async fn end_friend_sessions(
    state: &AppState,
    owner: &str,
    friend: &str,
    host_id: Option<&str>,
) -> Result<(), AppError> {
    let ids = sqlx::query_scalar::<_, String>(
        "SELECT s.id FROM connection_sessions s JOIN guest_access_grants g ON g.id = s.guest_grant_id \
         WHERE s.user_id = $1 AND g.user_id = $1 AND g.friend_user_id = $2 \
           AND ($3::text IS NULL OR g.host_device_id = $3) AND s.state IN ('pending', 'accepted')",
    )
    .bind(owner)
    .bind(friend)
    .bind(host_id)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    let owner_auth = AuthContext {
        user_id: owner.to_owned(),
        auth_session_id: String::new(),
        access_digest: String::new(),
        guest: None,
    };
    for id in ids {
        let session = sessions::fetch_owned(state, owner, &id).await?;
        match sessions::transition_to_ended(
            state,
            &owner_auth,
            &session,
            "disconnected",
            Some("friend_access_removed".into()),
        )
        .await
        {
            // Ended at the same moment by someone else: nothing left to do.
            Ok(()) | Err(AppError::Conflict(_)) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

pub(super) async fn accepted_friend(
    state: &AppState,
    user_id: &str,
    id: &str,
) -> Result<String, AppError> {
    sqlx::query_scalar::<_, String>(
        "SELECT CASE WHEN requester_user_id = $2 THEN addressee_user_id ELSE requester_user_id END \
         FROM friendships WHERE id = $1 AND state = 'accepted' \
           AND (requester_user_id = $2 OR addressee_user_id = $2)",
    )
    .bind(id)
    .bind(user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)
}

async fn list(state: &AppState, user_id: &str) -> Result<Vec<Friend>, AppError> {
    let rows = sqlx::query(
        "SELECT f.id, f.state, f.created_at, f.accepted_at, f.requester_user_id, u.id AS other_id, u.display_name \
         FROM friendships f JOIN users u ON u.id = CASE WHEN f.requester_user_id = $1 \
              THEN f.addressee_user_id ELSE f.requester_user_id END \
         WHERE f.requester_user_id = $1 OR f.addressee_user_id = $1 \
         ORDER BY lower(u.display_name), f.id LIMIT 500",
    )
    .bind(user_id)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    let shares = sqlx::query(
        "SELECT friend_user_id, host_device_id, allow_control, region_json FROM friend_device_access \
         WHERE owner_user_id = $1 ORDER BY created_at, host_device_id",
    )
    .bind(user_id)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    rows.into_iter()
        .map(|row| {
            let other: String = row.try_get("other_id").map_err(AppError::from_db)?;
            let current: String = row.try_get("state").map_err(AppError::from_db)?;
            let requester: String = row
                .try_get("requester_user_id")
                .map_err(AppError::from_db)?;
            let shared = if current == "accepted" {
                shares
                    .iter()
                    .filter(|share| {
                        share.try_get::<String, _>("friend_user_id").ok().as_deref()
                            == Some(other.as_str())
                    })
                    .map(|share| {
                        Ok(SharedComputer {
                            host_device_id: share
                                .try_get("host_device_id")
                                .map_err(AppError::from_db)?,
                            allow_control: share
                                .try_get("allow_control")
                                .map_err(AppError::from_db)?,
                            shared_region: parse_region(
                                share.try_get("region_json").map_err(AppError::from_db)?,
                            ),
                        })
                    })
                    .collect::<Result<Vec<_>, AppError>>()?
            } else {
                Vec::new()
            };
            Ok(Friend {
                id: row.try_get("id").map_err(AppError::from_db)?,
                name: row.try_get("display_name").map_err(AppError::from_db)?,
                state: match (current.as_str(), requester == user_id) {
                    ("accepted", _) => "accepted",
                    (_, true) => "outgoing",
                    _ => "incoming",
                },
                created_at: row.try_get("created_at").map_err(AppError::from_db)?,
                accepted_at: row.try_get("accepted_at").map_err(AppError::from_db)?,
                shared,
            })
        })
        .collect()
}

/// Tells every signed-in app of these accounts to reload its friends list.
async fn notify(state: &AppState, users: &[&str]) {
    for user in users {
        if let Err(error) =
            events::publish(state, user, None, "friends.changed", serde_json::json!({})).await
        {
            tracing::warn!(error = %error, "friend notification failed");
        }
    }
}

async fn ensure_code(state: &AppState, user_id: &str) -> Result<String, AppError> {
    for _ in 0..5 {
        let current =
            sqlx::query_scalar::<_, Option<String>>("SELECT friend_code FROM users WHERE id = $1")
                .bind(user_id)
                .fetch_optional(&state.pool)
                .await
                .map_err(AppError::from_db)?
                .ok_or(AppError::Unauthorized)?;
        if let Some(code) = current {
            return Ok(code);
        }
        // A clash with another account's code fails the unique index; try a
        // new code then.
        let _ = set_code(state, user_id, &generate_code()).await;
    }
    Err(AppError::Unavailable)
}

async fn set_code(state: &AppState, user_id: &str, code: &str) -> Result<(), sqlx::Error> {
    let mut tx: Transaction<'_, Postgres> = state.pool.begin().await?;
    sqlx::query("UPDATE users SET friend_code = $1 WHERE id = $2 AND friend_code IS NULL")
        .bind(code)
        .bind(user_id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await
}

fn generate_code() -> String {
    (0..CODE_LENGTH)
        .map(|_| char::from(CODE_ALPHABET[OsRng.gen_range(0..CODE_ALPHABET.len())]))
        .collect()
}

/// Accepts `ABCD-2345`, `abcd 2345` or `ABCD2345`.
fn normalize_code(value: &str) -> Option<String> {
    let code: String = value
        .chars()
        .filter(|character| !matches!(character, ' ' | '-'))
        .map(|character| character.to_ascii_uppercase())
        .collect();
    (code.len() == CODE_LENGTH && code.bytes().all(|byte| CODE_ALPHABET.contains(&byte)))
        .then_some(code)
}

fn format_code(code: &str) -> String {
    if code.len() == CODE_LENGTH {
        format!("{}-{}", &code[..4], &code[4..])
    } else {
        code.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn friend_codes_are_read_in_any_common_form() {
        assert_eq!(normalize_code("abcd-2345").as_deref(), Some("ABCD2345"));
        assert_eq!(normalize_code(" ABCD 2345 ").as_deref(), Some("ABCD2345"));
        // 0, 1, I and O are left out so they cannot be misread.
        assert_eq!(normalize_code("ABCD-0123"), None);
        assert_eq!(normalize_code("ABC-2345"), None);
        assert_eq!(format_code("ABCD2345"), "ABCD-2345");
        let generated = generate_code();
        assert_eq!(
            normalize_code(&generated).as_deref(),
            Some(generated.as_str())
        );
    }

    #[test]
    fn shared_regions_validate_bounds_and_collapse_full_screen() {
        assert_eq!(clean_shared_region(None).ok(), Some(None));
        assert_eq!(
            clean_shared_region(Some(SharedRegion {
                x: 0,
                y: 0,
                width: 10_000,
                height: 10_000,
                label: Some("Full".into()),
            }))
            .ok(),
            Some(None)
        );
        let cleaned = clean_shared_region(Some(SharedRegion {
            x: 5_000,
            y: 0,
            width: 5_000,
            height: 10_000,
            label: Some("  VS Code\n ".into()),
        }))
        .ok()
        .flatten();
        assert_eq!(
            cleaned,
            Some(SharedRegion {
                x: 5_000,
                y: 0,
                width: 5_000,
                height: 10_000,
                label: Some("VS Code".into()),
            })
        );
        assert!(
            clean_shared_region(Some(SharedRegion {
                x: 8_000,
                y: 0,
                width: 3_000,
                height: 10_000,
                label: None,
            }))
            .is_err()
        );
        assert!(
            clean_shared_region(Some(SharedRegion {
                x: 0,
                y: 0,
                width: 400,
                height: 10_000,
                label: None,
            }))
            .is_err()
        );
    }
}
