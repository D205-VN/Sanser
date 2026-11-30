use std::{
    collections::HashMap,
    sync::Arc,
    time::{Duration, Instant},
};

use sqlx::PgPool;
use tokio::sync::{Mutex, broadcast};

use crate::{config::Config, models::EventEnvelope, relay::RelayHub, websocket::SignalHub};

#[derive(Clone)]
pub struct AppState {
    pub shutdown: tokio_util::sync::CancellationToken,
    pub config: Arc<Config>,
    pub pool: PgPool,
    pub events: broadcast::Sender<EventEnvelope>,
    pub signaling: Arc<SignalHub>,
    pub relay: Arc<RelayHub>,
    pub udp_relay: Arc<crate::udp_relay::UdpRelayHub>,
    pub general_limiter: RateLimiter,
    pub login_limiter: RateLimiter,
    pub voice_lab_limiter: RateLimiter,
    /// Outgoing mail for sign-in and sign-up codes.
    pub mailer: crate::mailer::Mailer,
    /// Verification emails sent per address.
    pub email_limiter: RateLimiter,
    /// Guest code redemption attempts per client address.
    pub guest_redeem_limiter: RateLimiter,
    /// Guest code redemption attempts across all clients.
    pub guest_redeem_global_limiter: RateLimiter,
    pub recording_consents: Arc<crate::recording_consent::RecordingConsents>,
    /// Exam screenshots and watch requests (memory only).
    pub exam_live: Arc<crate::exam_live::ExamLive>,
    /// Exam heartbeats per student seat. A class behind one school address
    /// would trip the per-address limit, so heartbeats are counted here.
    pub exam_heartbeat_limiter: RateLimiter,
    /// Exam code attempts per account.
    pub exam_join_limiter: RateLimiter,
    /// Friend-code lookups per account, so codes cannot be guessed.
    pub friend_add_limiter: RateLimiter,
    /// Screens sent between heartbeats, per exam seat.
    pub exam_screen_limiter: RateLimiter,
    pub exam_watched_screen_limiter: RateLimiter,
    pub exam_screens_poll_limiter: RateLimiter,
    /// Stream advisor requests per account (each may run a language model).
    pub advisor_limiter: RateLimiter,
    /// Live advisor measurements a viewer may start, per user.
    pub advisor_probe_limiter: RateLimiter,
    pub advisor_probes: Arc<crate::advisor_probe::ProbeStore>,
}

impl AppState {
    pub fn new(config: Config, pool: PgPool) -> Self {
        let general_limit = config.general_rate_limit_per_minute;
        let login_limit = config.login_rate_limit_per_ten_minutes;
        let (events, _) = broadcast::channel(256);
        let mailer = crate::mailer::Mailer::from_config(
            config.resend.as_ref(),
            config.smtp.as_ref(),
        )
        .unwrap_or_else(|error| {
            tracing::error!(error = %error, "email configuration is unusable; email codes are off");
            crate::mailer::Mailer::Disabled
        });
        Self {
            shutdown: tokio_util::sync::CancellationToken::new(),
            config: Arc::new(config),
            mailer,
            pool,
            events,
            signaling: Arc::new(SignalHub::default()),
            relay: Arc::new(RelayHub::default()),
            udp_relay: Arc::new(crate::udp_relay::UdpRelayHub::default()),
            general_limiter: RateLimiter::new(general_limit, Duration::from_secs(60)),
            login_limiter: RateLimiter::new(login_limit, Duration::from_secs(600)),
            voice_lab_limiter: RateLimiter::new(12, Duration::from_secs(60)),
            email_limiter: RateLimiter::new(8, Duration::from_secs(3600)),
            guest_redeem_limiter: RateLimiter::new(20, Duration::from_secs(600)),
            guest_redeem_global_limiter: RateLimiter::new(600, Duration::from_secs(60)),
            recording_consents: Arc::default(),
            exam_live: Arc::default(),
            exam_heartbeat_limiter: RateLimiter::new(40, Duration::from_secs(60)),
            exam_join_limiter: RateLimiter::new(20, Duration::from_secs(600)),
            friend_add_limiter: RateLimiter::new(20, Duration::from_secs(600)),
            exam_screen_limiter: RateLimiter::new(90, Duration::from_secs(60)),
            // Four a second while the supervisor has the student open.
            exam_watched_screen_limiter: RateLimiter::new(320, Duration::from_secs(60)),
            // The supervisor polls four times a second while a student is open.
            exam_screens_poll_limiter: RateLimiter::new(400, Duration::from_secs(60)),
            advisor_limiter: RateLimiter::new(10, Duration::from_secs(600)),
            advisor_probe_limiter: RateLimiter::new(10, Duration::from_secs(600)),
            advisor_probes: Arc::default(),
        }
    }
}

#[derive(Clone)]
pub struct RateLimiter {
    inner: Arc<Mutex<HashMap<String, RateWindow>>>,
    max_requests: u32,
    window: Duration,
}

struct RateWindow {
    started: Instant,
    count: u32,
    last_seen: Instant,
}

impl RateLimiter {
    pub fn new(max_requests: u32, window: Duration) -> Self {
        Self {
            inner: Arc::new(Mutex::new(HashMap::new())),
            max_requests,
            window,
        }
    }

    pub async fn check(&self, key: impl Into<String>) -> bool {
        let now = Instant::now();
        let mut windows = self.inner.lock().await;
        if windows.len() > 20_000 {
            let retention = self.window.saturating_mul(2);
            windows.retain(|_, entry| now.duration_since(entry.last_seen) < retention);
        }

        let entry = windows.entry(key.into()).or_insert(RateWindow {
            started: now,
            count: 0,
            last_seen: now,
        });
        if now.duration_since(entry.started) >= self.window {
            entry.started = now;
            entry.count = 0;
        }
        entry.last_seen = now;
        if entry.count >= self.max_requests {
            return false;
        }
        entry.count += 1;
        true
    }
}
