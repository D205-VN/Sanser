pub mod advisor_probe;
pub mod auth;
mod client_address;
pub mod config;
pub mod db;
pub mod error;
mod events;
pub mod exam_live;
pub mod mailer;
mod middleware;
pub mod models;
pub mod recording_consent;
pub mod relay;
pub mod routes;
pub mod state;
mod time;
pub mod udp_relay;
pub mod voice_lab;
pub mod websocket;

use std::{net::SocketAddr, time::Duration};

use axum::{
    Router,
    extract::{DefaultBodyLimit, Request},
    http::{Method, header},
    middleware as axum_middleware,
    response::IntoResponse,
    routing::{delete, get, patch, post, put},
    serve::ListenerExt,
};
use thiserror::Error;
use tokio_util::sync::CancellationToken;
use tower_http::{
    cors::CorsLayer,
    trace::{DefaultOnResponse, TraceLayer},
};
use tracing::Level;

use crate::{
    config::Config,
    error::{AppError, AppError::NotFound},
    state::AppState,
};

#[derive(Debug, Error)]
pub enum ServerError {
    #[error("database initialization failed")]
    Database(#[source] AppError),
    #[error("failed to bind server socket: {0}")]
    Bind(#[source] std::io::Error),
    #[error("server terminated with an I/O error: {0}")]
    Serve(#[source] std::io::Error),
}

pub fn build_router(state: AppState) -> Router {
    let cors = CorsLayer::new()
        .allow_origin(state.config.allowed_origins.clone())
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PATCH,
            Method::PUT,
            Method::DELETE,
            Method::OPTIONS,
        ])
        .allow_headers([
            header::ACCEPT,
            header::AUTHORIZATION,
            header::CONTENT_TYPE,
            middleware::REQUEST_ID_HEADER.clone(),
        ])
        .expose_headers([middleware::REQUEST_ID_HEADER.clone()])
        .max_age(Duration::from_secs(600));

    Router::new()
        .route("/rtc", get(voice_lab::gateway::socket))
        .route("/rtc/v1", get(voice_lab::gateway::socket))
        .route("/rtc/validate", get(voice_lab::gateway::validate))
        .route("/rtc/v1/validate", get(voice_lab::gateway::validate))
        .route(
            "/api/v2/voice-lab/capabilities",
            get(voice_lab::capabilities),
        )
        .route("/api/v2/auth/register", post(routes::auth::register))
        .route("/api/v2/auth/login", post(routes::auth::login))
        .route("/api/v2/auth/logout", post(routes::auth::logout))
        .route("/api/v2/auth/refresh", post(routes::auth::refresh))
        .route(
            "/api/v2/auth/email/verify",
            post(routes::email_verification::verify),
        )
        .route(
            "/api/v2/auth/email/resend",
            post(routes::email_verification::resend),
        )
        .route(
            "/api/v2/auth/password/forgot",
            post(routes::password_reset::forgot),
        )
        .route(
            "/api/v2/auth/password/check",
            post(routes::password_reset::check),
        )
        .route(
            "/api/v2/auth/password/reset",
            post(routes::password_reset::reset),
        )
        .route("/api/v2/account", get(routes::account::get_account))
        .route(
            "/api/v2/guest/grants",
            get(routes::guest::list).post(routes::guest::create),
        )
        .route(
            "/api/v2/guest/grants/{id}/revoke",
            post(routes::guest::revoke),
        )
        .route("/api/v2/guest/redeem", post(routes::guest::redeem))
        .route(
            "/api/v2/friends",
            get(routes::friends::overview).post(routes::friends::add),
        )
        .route("/api/v2/friends/code", post(routes::friends::new_code))
        .route("/api/v2/friends/connect", post(routes::friends::connect))
        .route(
            "/api/v2/friends/sharing-invitations",
            get(routes::friend_sharing::incoming),
        )
        .route(
            "/api/v2/friends/sharing-invitations/{id}/respond",
            post(routes::friend_sharing::respond),
        )
        .route("/api/v2/friends/{id}", delete(routes::friends::remove))
        .route("/api/v2/friends/{id}/accept", post(routes::friends::accept))
        .route(
            "/api/v2/friends/{id}/computers",
            get(routes::friends::computers),
        )
        .route(
            "/api/v2/friends/{id}/access",
            put(routes::friends::set_access),
        )
        .route(
            "/api/v2/account/password",
            post(routes::account::change_password),
        )
        .route(
            "/api/v2/account/sessions",
            get(routes::account::list_login_sessions),
        )
        .route(
            "/api/v2/account/sessions/{id}",
            delete(routes::account::revoke_login_session),
        )
        .route("/api/v2/account/history", get(routes::history::list))
        .route("/api/v2/devices", get(routes::devices::list))
        .route("/api/v2/devices/register", post(routes::devices::register))
        .route(
            "/api/v2/devices/heartbeat",
            post(routes::devices::heartbeat),
        )
        .route("/api/v2/devices/offline", post(routes::devices::offline))
        .route(
            "/api/v2/devices/{id}",
            patch(routes::devices::update).delete(routes::devices::remove),
        )
        .route(
            "/api/v2/devices/{id}/wake-on-lan",
            put(routes::wake::set).delete(routes::wake::clear),
        )
        .route(
            "/api/v2/sessions",
            get(routes::sessions::list).post(routes::sessions::create),
        )
        .route("/api/v2/sessions/{id}", get(routes::sessions::get))
        .route(
            "/api/v2/sessions/{id}/credentials",
            get(routes::sessions::credentials),
        )
        .route(
            "/api/v2/sessions/{id}/native-ready",
            post(routes::sessions::native_ready),
        )
        .route(
            "/api/v2/sessions/{id}/quality",
            post(routes::sessions::quality),
        )
        .route(
            "/api/v2/sessions/{id}/stream",
            post(routes::sessions::update_stream),
        )
        .route(
            "/api/v2/sessions/{id}/native-started",
            post(routes::sessions::native_started),
        )
        .route(
            "/api/v2/sessions/{id}/accept",
            post(routes::sessions::accept),
        )
        .route(
            "/api/v2/sessions/{id}/reject",
            post(routes::sessions::reject),
        )
        .route(
            "/api/v2/sessions/{id}/disconnect",
            post(routes::sessions::disconnect),
        )
        .route(
            "/api/v2/sessions/{id}/recording",
            get(routes::recording::get).post(routes::recording::update),
        )
        .route("/api/v2/network/ice", get(routes::network::ice))
        .route(
            "/api/v2/sharing",
            get(routes::sharing::list).post(routes::sharing::create),
        )
        .route("/api/v2/sharing/{id}", get(routes::sharing::get))
        .route(
            "/api/v2/sharing/{id}/voice-lab/credentials",
            post(voice_lab::credentials),
        )
        .route("/api/v2/sharing/{id}/invite", post(routes::sharing::invite))
        .route(
            "/api/v2/sharing/{id}/friends",
            get(routes::friend_sharing::list_for_group).post(routes::friend_sharing::invite),
        )
        .route(
            "/api/v2/sharing/{id}/friends/{invite}/cancel",
            post(routes::friend_sharing::cancel),
        )
        .route(
            "/api/v2/sharing/{id}/members/{member}/respond",
            post(routes::sharing::respond),
        )
        .route("/api/v2/sharing/{id}/stop", post(routes::sharing::stop))
        .route(
            "/api/v2/sharing/{id}/heartbeat",
            post(routes::sharing::heartbeat),
        )
        .route(
            "/api/v2/sharing/{id}/members/{member}/remove",
            post(routes::sharing::remove),
        )
        .route(
            "/api/v2/exams",
            get(routes::exams::list).post(routes::exams::create),
        )
        .route(
            "/api/v2/exams/{id}",
            get(routes::exams::get).patch(routes::exams::update),
        )
        .route("/api/v2/exams/{id}/end", post(routes::exams::end))
        .route("/api/v2/exams/{id}/screens", get(routes::exams::screens))
        .route(
            "/api/v2/exams/{id}/members/{member}/action",
            post(routes::exams::member_action),
        )
        .route("/api/v2/exam-members", post(routes::exams::join))
        .route(
            "/api/v2/exam-members/{member}",
            get(routes::exams::member_policy),
        )
        .route(
            "/api/v2/exam-members/{member}/heartbeat",
            post(routes::exams::heartbeat),
        )
        .route(
            "/api/v2/exam-members/{member}/unlock",
            post(routes::exams::unlock),
        )
        .route(
            "/api/v2/exam-members/{member}/screen",
            post(routes::exams::screen),
        )
        .route(
            "/api/v2/advisor/stream",
            get(routes::advisor::status).post(routes::advisor::advise),
        )
        .route(
            "/api/v2/advisor/probes",
            get(routes::probes::pending).post(routes::probes::create),
        )
        .route("/api/v2/advisor/probes/{probe}", get(routes::probes::show))
        .route(
            "/api/v2/advisor/probes/{probe}/upload",
            post(routes::probes::upload)
                .layer(DefaultBodyLimit::max(advisor_probe::CHUNK_BYTES + 1_024)),
        )
        .route(
            "/api/v2/advisor/probes/{probe}/download",
            get(routes::probes::download),
        )
        .route(
            "/api/v2/advisor/probes/{probe}/result",
            post(routes::probes::finish),
        )
        .route("/api/docs", get(routes::docs::page))
        .route("/api/openapi.json", get(routes::docs::openapi))
        .route("/api/v2/health", get(routes::system::health))
        .route("/api/v2/readiness", get(routes::system::readiness))
        .route("/api/v2/events", get(websocket::events_socket))
        .route("/api/v2/signaling", get(websocket::signaling_socket))
        .route("/api/v2/relay", get(relay::relay_socket))
        .route("/api/v2/relay/udp", get(udp_relay::relay_socket))
        .fallback(api_not_found)
        .method_not_allowed_fallback(method_not_allowed)
        .with_state(state.clone())
        .layer(DefaultBodyLimit::max(state.config.body_limit_bytes))
        .layer(
            TraceLayer::new_for_http()
                .make_span_with(|request: &Request| {
                    tracing::info_span!(
                        "http_request",
                        method = %request.method(),
                        uri = %request.uri().path(),
                        request_id = request
                            .headers()
                            .get(&middleware::REQUEST_ID_HEADER)
                            .and_then(|value| value.to_str().ok())
                            .unwrap_or("unknown")
                    )
                })
                .on_response(DefaultOnResponse::new().level(Level::INFO)),
        )
        .layer(axum_middleware::from_fn_with_state(
            state.clone(),
            middleware::timeout,
        ))
        .layer(axum_middleware::from_fn_with_state(
            state,
            middleware::rate_limit,
        ))
        .layer(cors)
        .layer(axum_middleware::from_fn(middleware::request_id))
}

pub async fn serve(config: Config) -> Result<(), ServerError> {
    let address = SocketAddr::new(config.host, config.port);
    let pool = db::connect(&config).await.map_err(ServerError::Database)?;
    let state = AppState::new(config, pool.clone());
    let listener = tokio::net::TcpListener::bind(address)
        .await
        .map_err(ServerError::Bind)?;
    let cancellation = state.shutdown.clone();
    let udp_task = if let Some(address) = state.config.udp_relay_bind {
        let socket = tokio::net::UdpSocket::bind(address)
            .await
            .map_err(ServerError::Bind)?;
        let hub = state.udp_relay.clone();
        let stop = cancellation.clone();
        tracing::info!(%address, "Sanser UDP relay listening");
        Some(tokio::spawn(async move { hub.run(socket, stop).await }))
    } else {
        None
    };
    let cleanup_task = spawn_cleanup(state.clone(), cancellation.clone());
    let voice_closer = voice_lab::spawn_room_closer(state.clone(), cancellation.clone());
    tracing::info!(address = %listener.local_addr().unwrap_or(address), "Sanser API server listening");

    let result = axum::serve(
        listener.tap_io(|stream| {
            if let Err(error) = stream.set_nodelay(true) {
                tracing::warn!(%error, "Could not disable TCP buffering for relay input");
            }
        }),
        build_router(state).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal(cancellation.clone()))
    .await
    .map_err(ServerError::Serve);
    cancellation.cancel();
    let _ = cleanup_task.await;
    if let Some(task) = voice_closer {
        let _ = task.await;
    }
    if let Some(task) = udp_task {
        let _ = task.await;
    }
    pool.close().await;
    result
}

fn spawn_cleanup(state: AppState, cancellation: CancellationToken) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(60));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                _ = cancellation.cancelled() => break,
                _ = interval.tick() => {
                    let now = time::now_unix();
                    let offline_before = now.saturating_sub(
                        i64::try_from(state.config.device_offline_after.as_secs()).unwrap_or(i64::MAX)
                    );
                    let pending_before = now.saturating_sub(
                        i64::try_from(state.config.pending_session_ttl.as_secs()).unwrap_or(i64::MAX)
                    );
                    db::cleanup(&state.pool, now, offline_before, pending_before).await;
                    routes::email_verification::cleanup(&state.pool, now).await;
                    routes::guest::cleanup(&state.pool, now).await;
                    routes::exams::cleanup(&state.pool, now).await;
                }
            }
        }
    })
}

async fn shutdown_signal(cancellation: CancellationToken) {
    #[cfg(unix)]
    {
        let terminate = async {
            match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                Ok(mut signal) => {
                    signal.recv().await;
                }
                Err(error) => {
                    tracing::warn!(error = %error, "failed to install SIGTERM handler");
                    std::future::pending::<()>().await;
                }
            }
        };
        tokio::select! {
            result = tokio::signal::ctrl_c() => {
                if let Err(error) = result {
                    tracing::warn!(error = %error, "failed to listen for Ctrl-C");
                }
            },
            _ = terminate => {},
            _ = cancellation.cancelled() => {},
        }
    }
    #[cfg(not(unix))]
    tokio::select! {
        result = tokio::signal::ctrl_c() => {
            if let Err(error) = result {
                tracing::warn!(error = %error, "failed to listen for Ctrl-C");
            }
        },
        _ = cancellation.cancelled() => {},
    }
    cancellation.cancel();
}

async fn api_not_found() -> AppError {
    NotFound
}

async fn method_not_allowed() -> impl IntoResponse {
    (
        axum::http::StatusCode::METHOD_NOT_ALLOWED,
        axum::Json(serde_json::json!({
            "error": {"code": "method_not_allowed", "message": "method not allowed"}
        })),
    )
}
