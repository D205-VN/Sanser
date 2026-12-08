//! Inviting friends to a multi-viewer sharing group.
//!
//! The owner invites a friend (not one of the friend's computers: the owner
//! cannot see those). The friend picks the computer when accepting. Accepting
//! works like a friend connection: a temporary device and a token scoped to
//! one view-only session inside the owner's account, so every session,
//! signaling, relay and voice check stays inside that account. The session is
//! a normal sharing seat, so the owner's existing remove and stop end it.

use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use sanser_core::NetworkMode;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AuthContext, audit},
    error::{ApiJson, AppError},
    events,
    models::SharingGroup,
    routes::{devices, friends, guest, sessions, sharing},
    state::AppState,
    time::now_unix,
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InviteFriend {
    /// The friendship id from the friends list.
    friend_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RespondFriendInvite {
    accept: bool,
    #[serde(default)]
    requester_device_id: Option<String>,
}

/// What the owner sees about a friend invited to the group.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupFriendInvite {
    id: String,
    friend_id: String,
    name: String,
    state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    member_id: Option<String>,
}

/// What the invited friend sees.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingFriendInvite {
    id: String,
    sharing_id: String,
    owner_name: String,
    host_name: String,
    created_at: i64,
}

const OPEN_GROUP: &str = "('preparing','active')";

/// The friends invited to one of your sharing groups.
pub async fn list_for_group(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
) -> Result<Json<Vec<GroupFriendInvite>>, AppError> {
    let sharing_id = sessions::validate_uuid(&value, "sharingId")?;
    sharing::fetch(&state, &auth.user_id, &sharing_id).await?;
    Ok(Json(
        group_invites(&state, &auth.user_id, &sharing_id).await?,
    ))
}

/// Invites a friend to watch your sharing group.
pub async fn invite(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<InviteFriend>,
) -> Result<Json<Vec<GroupFriendInvite>>, AppError> {
    let sharing_id = sessions::validate_uuid(&value, "sharingId")?;
    let friendship = sessions::validate_uuid(&request.friend_id, "friendId")?;
    let friend = friends::accepted_friend(&state, &auth.user_id, &friendship).await?;
    let mut tx = state.pool.begin().await.map_err(AppError::from_db)?;
    let group = sqlx::query(&format!(
        "SELECT max_viewers FROM sharing_groups WHERE id=$1 AND user_id=$2 AND state IN {OPEN_GROUP} FOR UPDATE"
    ))
    .bind(&sharing_id)
    .bind(&auth.user_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(AppError::from_db)?
    .ok_or_else(|| AppError::Conflict("sharing group has stopped".into()))?;
    let max: i16 = group.try_get("max_viewers").map_err(AppError::from_db)?;
    // Seats already taken plus friends who may still accept.
    let used = sqlx::query_scalar::<_, i64>(
        "SELECT (SELECT COUNT(*) FROM sharing_members WHERE sharing_id=$1 AND state IN ('invited','accepted')) \
              + (SELECT COUNT(*) FROM sharing_friend_invites WHERE sharing_id=$1 AND state='invited')",
    )
    .bind(&sharing_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if used >= i64::from(max) {
        return Err(AppError::Conflict(
            "sharing group is full (maximum 3 viewers)".into(),
        ));
    }
    let now = now_unix();
    // A friend who left or was removed may be invited again.
    sqlx::query(
        "UPDATE sharing_friend_invites i SET state='removed',updated_at=$1 WHERE i.sharing_id=$2 AND i.state='accepted' \
         AND NOT EXISTS(SELECT 1 FROM sharing_members m WHERE m.id=i.member_id AND m.state='accepted')",
    )
    .bind(now)
    .bind(&sharing_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    let inserted = sqlx::query(
        "INSERT INTO sharing_friend_invites(id,sharing_id,owner_user_id,friend_user_id,state,created_at,updated_at) \
         VALUES($1,$2,$3,$4,'invited',$5,$5) ON CONFLICT DO NOTHING",
    )
    .bind(Uuid::new_v4().to_string())
    .bind(&sharing_id)
    .bind(&auth.user_id)
    .bind(&friend)
    .bind(now)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if inserted.rows_affected() == 0 {
        return Err(AppError::Conflict(
            "this friend is already invited to the sharing group".into(),
        ));
    }
    tx.commit().await.map_err(AppError::from_db)?;
    notify(&state, &friend, "sharing.friend_invited", &sharing_id).await;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "sharing.friend.invite",
        Some("sharing_group"),
        Some(&sharing_id),
        serde_json::json!({}),
    )
    .await;
    Ok(Json(
        group_invites(&state, &auth.user_id, &sharing_id).await?,
    ))
}

/// Withdraws an invitation the friend has not answered yet. A friend who
/// already joined is removed like any viewer, with the member remove route.
pub async fn cancel(
    State(state): State<AppState>,
    auth: AuthContext,
    Path((value, invite)): Path<(String, String)>,
) -> Result<Json<Vec<GroupFriendInvite>>, AppError> {
    let sharing_id = sessions::validate_uuid(&value, "sharingId")?;
    let invite = sessions::validate_uuid(&invite, "inviteId")?;
    let friend = sqlx::query_scalar::<_, String>(
        "UPDATE sharing_friend_invites SET state='removed',updated_at=$1 \
         WHERE id=$2 AND sharing_id=$3 AND owner_user_id=$4 AND state='invited' RETURNING friend_user_id",
    )
    .bind(now_unix())
    .bind(&invite)
    .bind(&sharing_id)
    .bind(&auth.user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    notify(&state, &friend, "sharing.friend_invited", &sharing_id).await;
    Ok(Json(
        group_invites(&state, &auth.user_id, &sharing_id).await?,
    ))
}

/// Sharing invitations from your friends that are still open.
pub async fn incoming(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<Json<Vec<IncomingFriendInvite>>, AppError> {
    let rows = sqlx::query(&format!(
        "SELECT i.id, i.sharing_id, i.created_at, u.display_name, d.name AS host_name \
         FROM sharing_friend_invites i \
         JOIN sharing_groups g ON g.id=i.sharing_id AND g.user_id=i.owner_user_id AND g.state IN {OPEN_GROUP} \
         JOIN users u ON u.id=i.owner_user_id \
         JOIN devices d ON d.id=g.host_device_id AND d.user_id=g.user_id \
         JOIN friendships f ON f.state='accepted' AND ( \
              (f.requester_user_id=i.owner_user_id AND f.addressee_user_id=i.friend_user_id) \
           OR (f.addressee_user_id=i.owner_user_id AND f.requester_user_id=i.friend_user_id)) \
         WHERE i.friend_user_id=$1 AND i.state='invited' ORDER BY i.created_at DESC LIMIT 20"
    ))
    .bind(&auth.user_id)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    rows.into_iter()
        .map(|row| {
            Ok(IncomingFriendInvite {
                id: row.try_get("id")?,
                sharing_id: row.try_get("sharing_id")?,
                owner_name: row.try_get("display_name")?,
                host_name: row.try_get("host_name")?,
                created_at: row.try_get("created_at")?,
            })
        })
        .collect::<Result<Vec<_>, sqlx::Error>>()
        .map(Json)
        .map_err(AppError::from_db)
}

/// Declines, or accepts with one of your computers. Accepting answers with
/// a token scoped to the new view-only session, used like a guest token.
pub async fn respond(
    State(state): State<AppState>,
    auth: AuthContext,
    Path(value): Path<String>,
    ApiJson(request): ApiJson<RespondFriendInvite>,
) -> Result<Response, AppError> {
    let invite_id = sessions::validate_uuid(&value, "inviteId")?;
    let invite = sqlx::query(
        "SELECT sharing_id, owner_user_id FROM sharing_friend_invites WHERE id=$1 AND friend_user_id=$2 AND state='invited'",
    )
    .bind(&invite_id)
    .bind(&auth.user_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(AppError::from_db)?
    .ok_or(AppError::NotFound)?;
    let sharing_id: String = invite.try_get("sharing_id").map_err(AppError::from_db)?;
    let owner: String = invite.try_get("owner_user_id").map_err(AppError::from_db)?;

    if !request.accept {
        sqlx::query("UPDATE sharing_friend_invites SET state='declined',updated_at=$1 WHERE id=$2 AND state='invited'")
            .bind(now_unix())
            .bind(&invite_id)
            .execute(&state.pool)
            .await
            .map_err(AppError::from_db)?;
        notify(&state, &owner, "sharing.updated", &sharing_id).await;
        return Ok(StatusCode::NO_CONTENT.into_response());
    }

    let requester_id = sessions::validate_uuid(
        request.requester_device_id.as_deref().unwrap_or_default(),
        "requesterDeviceId",
    )?;
    let requester = devices::fetch_owned(&state, &auth.user_id, &requester_id).await?;
    sharing::ensure_role(&requester, "client")?;
    sessions::ensure_device_online(&state, &requester)?;
    let group: SharingGroup = sharing::fetch(&state, &owner, &sharing_id).await?;
    let host = devices::fetch_owned(&state, &owner, &group.host_device_id).await?;
    sharing::ensure_role(&host, "host")?;
    sessions::ensure_device_online(&state, &host)
        .map_err(|_| AppError::Conflict("Your friend's computer is offline.".into()))?;
    sessions::native_wire_protocol(&host, &requester)?;
    let network_mode: NetworkMode = sharing::viewer_network_mode(
        group.network_mode,
        &requester.platform,
        &requester.sanser_version,
    )?;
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
    // Group first, as every other sharing path locks it.
    let locked = sqlx::query(&format!(
        "SELECT max_viewers FROM sharing_groups WHERE id=$1 AND user_id=$2 AND state IN {OPEN_GROUP} FOR UPDATE"
    ))
    .bind(&sharing_id)
    .bind(&owner)
    .fetch_optional(&mut *tx)
    .await
    .map_err(AppError::from_db)?
    .ok_or_else(|| AppError::Conflict("sharing group has stopped".into()))?;
    let still_open = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT 1 FROM sharing_friend_invites i JOIN friendships f ON f.state='accepted' AND ( \
              (f.requester_user_id=i.owner_user_id AND f.addressee_user_id=i.friend_user_id) \
           OR (f.addressee_user_id=i.owner_user_id AND f.requester_user_id=i.friend_user_id)) \
         WHERE i.id=$1 AND i.state='invited')",
    )
    .bind(&invite_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    if !still_open {
        return Err(AppError::NotFound);
    }
    if devices::computers_busy(&mut tx, &auth.user_id, &[&requester_id], true).await? {
        return Err(AppError::Conflict(
            "This computer already has an active session.".into(),
        ));
    }
    let max: i16 = locked.try_get("max_viewers").map_err(AppError::from_db)?;
    let slots = sqlx::query_scalar::<_, i16>(
        "SELECT slot FROM sharing_members WHERE sharing_id=$1 AND state IN ('invited','accepted')",
    )
    .bind(&sharing_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    let slot = (1..=max)
        .find(|value| !slots.contains(value))
        .ok_or_else(|| AppError::Conflict("sharing group is full (maximum 3 viewers)".into()))?;

    let grant_id = Uuid::new_v4().to_string();
    let device_id = Uuid::new_v4().to_string();
    let session_id = Uuid::new_v4().to_string();
    let member_id = Uuid::new_v4().to_string();
    sqlx::query(
        "INSERT INTO guest_access_grants \
         (id, user_id, host_device_id, code_digest, password_hash, failed_attempts, created_at, expires_at, \
          redeemed_at, session_id, guest_device_id, guest_name, friend_user_id, friend_device_id) \
         VALUES ($1, $2, $3, NULL, NULL, 0, $4, $5, $4, $6, $7, $8, $9, $10)",
    )
    .bind(&grant_id)
    .bind(&owner)
    .bind(&group.host_device_id)
    .bind(now)
    .bind(now + friends::FRIEND_TOKEN_TTL_SECONDS)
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
    sqlx::query(
        "INSERT INTO connection_sessions \
         (id, user_id, requester_device_id, host_device_id, state, access_mode, network_mode, quality_profile, \
          requested_codec, selected_transport, sharing_id, created_at, updated_at, accepted_at, \
          guest_grant_id, guest_name, friend) \
         VALUES ($1, $2, $3, $4, 'accepted', 'view-only', $5, $6, 'h264', 'native', $7, $8, $8, $8, $9, $10, TRUE)",
    )
    .bind(&session_id)
    .bind(&owner)
    .bind(&device_id)
    .bind(&group.host_device_id)
    .bind(sessions::network_mode_str(network_mode))
    .bind(&group.quality_profile)
    .bind(&sharing_id)
    .bind(now)
    .bind(&grant_id)
    .bind(&name)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    sqlx::query(
        "INSERT INTO sharing_members(id,sharing_id,user_id,viewer_device_id,slot,state,session_id,created_at,updated_at) \
         VALUES($1,$2,$3,$4,$5,'accepted',$6,$7,$7)",
    )
    .bind(&member_id)
    .bind(&sharing_id)
    .bind(&owner)
    .bind(&device_id)
    .bind(slot)
    .bind(&session_id)
    .bind(now)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    sqlx::query(
        "UPDATE sharing_friend_invites SET state='accepted',member_id=$1,updated_at=$2 WHERE id=$3",
    )
    .bind(&member_id)
    .bind(now)
    .bind(&invite_id)
    .execute(&mut *tx)
    .await
    .map_err(AppError::from_db)?;
    sqlx::query(
        "UPDATE sharing_groups SET state='active',updated_at=$1 WHERE id=$2 AND user_id=$3",
    )
    .bind(now)
    .bind(&sharing_id)
    .bind(&owner)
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
        friends::FRIEND_TOKEN_TTL_SECONDS,
    )
    .await?;
    tx.commit().await.map_err(AppError::from_db)?;

    let session = sessions::fetch_owned(&state, &owner, &session_id).await?;
    events::publish(
        &state,
        &owner,
        Some(&session_id),
        "sharing.updated",
        serde_json::json!({"sharingId": sharing_id}),
    )
    .await?;
    audit(
        &state.pool,
        Some(&auth.user_id),
        "sharing.friend.join",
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

async fn group_invites(
    state: &AppState,
    owner: &str,
    sharing_id: &str,
) -> Result<Vec<GroupFriendInvite>, AppError> {
    let rows = sqlx::query(
        "SELECT i.id, i.state, i.member_id, f.id AS friendship_id, u.display_name \
         FROM sharing_friend_invites i JOIN users u ON u.id=i.friend_user_id \
         JOIN friendships f ON (f.requester_user_id=i.owner_user_id AND f.addressee_user_id=i.friend_user_id) \
                            OR (f.addressee_user_id=i.owner_user_id AND f.requester_user_id=i.friend_user_id) \
         WHERE i.sharing_id=$1 AND i.owner_user_id=$2 AND (i.state='invited' OR (i.state='accepted' AND EXISTS( \
               SELECT 1 FROM sharing_members m WHERE m.id=i.member_id AND m.state='accepted'))) \
         ORDER BY i.created_at",
    )
    .bind(sharing_id)
    .bind(owner)
    .fetch_all(&state.pool)
    .await
    .map_err(AppError::from_db)?;
    rows.into_iter()
        .map(|row| {
            Ok(GroupFriendInvite {
                id: row.try_get("id")?,
                friend_id: row.try_get("friendship_id")?,
                name: row.try_get("display_name")?,
                state: row.try_get("state")?,
                member_id: row.try_get("member_id")?,
            })
        })
        .collect::<Result<Vec<_>, sqlx::Error>>()
        .map_err(AppError::from_db)
}

async fn notify(state: &AppState, user: &str, kind: &str, sharing_id: &str) {
    if let Err(error) = events::publish(
        state,
        user,
        None,
        kind,
        serde_json::json!({"sharingId": sharing_id}),
    )
    .await
    {
        tracing::warn!(error = %error, "sharing friend notification failed");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requests_reject_unknown_fields() {
        assert!(serde_json::from_str::<InviteFriend>(r#"{"friendId":"f"}"#).is_ok());
        assert!(
            serde_json::from_str::<InviteFriend>(r#"{"friendId":"f","viewerDeviceId":"v"}"#)
                .is_err()
        );
        assert!(serde_json::from_str::<RespondFriendInvite>(r#"{"accept":false}"#).is_ok());
        assert!(serde_json::from_str::<RespondFriendInvite>(r#"{}"#).is_err());
    }
}
