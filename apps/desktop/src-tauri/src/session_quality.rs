//! What a session actually achieved, for the stream settings advisor.
//!
//! The viewer measures the control round trip over the real path and the
//! frames it completes; the host measures what reached the viewer and where
//! its rate control settled. Medians, so one stall does not decide.

use serde::Serialize;
use std::collections::BTreeMap;

use crate::models::EngineKind;

/// About an hour of one-second samples.
const MAX_VALUES: usize = 3_600;

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SessionQuality {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fps: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delivered_mbps: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub budget_mbps: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ceiling_mbps: Option<f64>,
    /// Seconds of samples behind these numbers.
    pub seconds: u64,
}

#[derive(Default)]
pub(crate) struct QualityTracker {
    rtt: Vec<f64>,
    fps: Vec<f64>,
    delivered: Vec<f64>,
    budget: Vec<f64>,
    last_completed: Option<(f64, u64)>,
    first_at_ms: Option<u64>,
    last_at_ms: Option<u64>,
}

fn push(values: &mut Vec<f64>, value: f64) {
    if value.is_finite() && value >= 0.0 {
        if values.len() == MAX_VALUES {
            values.remove(0);
        }
        values.push(value);
    }
}

fn median(values: &[f64]) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    let mut sorted = values.to_vec();
    sorted.sort_by(f64::total_cmp);
    let middle = sorted.len() / 2;
    let value = if sorted.len().is_multiple_of(2) {
        f64::midpoint(sorted[middle - 1], sorted[middle])
    } else {
        sorted[middle]
    };
    Some((value * 10.0).round() / 10.0)
}

impl QualityTracker {
    pub(crate) fn observe(
        &mut self,
        kind: EngineKind,
        source: &str,
        values: &BTreeMap<String, f64>,
        at_ms: u64,
    ) {
        match (kind, source) {
            // The legacy Windows host to Mac pair reports the same round
            // trip under its own name. Its frame counts follow screen changes
            // (an idle desktop sends few frames), so they say nothing about
            // what the link can carry and are left out.
            (EngineKind::Client, "SNV2_CONTROL_TIMING" | "SNINPUT_TIMING") => {
                if let Some(rtt) = values.get("appRttMs").filter(|ms| **ms < 5_000.0) {
                    push(&mut self.rtt, *rtt);
                    self.mark(at_ms);
                }
            }
            (EngineKind::Client, "SNV2_TRANSPORT_HEALTH") => {
                if let Some(completed) = values.get("completed").copied() {
                    if let Some((previous, previous_at)) = self.last_completed {
                        let elapsed = at_ms.saturating_sub(previous_at);
                        // Only steady one-second-ish gaps; a restart resets the count.
                        if (500..=5_000).contains(&elapsed) && completed >= previous {
                            #[allow(clippy::cast_precision_loss)]
                            push(
                                &mut self.fps,
                                (completed - previous) * 1_000.0 / elapsed as f64,
                            );
                        }
                    }
                    self.last_completed = Some((completed, at_ms));
                    self.mark(at_ms);
                }
            }
            (EngineKind::Host, "SNV2_TRANSPORT_HEALTH")
                if values.get("ready").is_some_and(|ready| *ready > 0.0) =>
            {
                if let Some(budget) = values.get("videoBudgetBps").filter(|bps| **bps > 0.0) {
                    push(&mut self.budget, budget / 1_000_000.0);
                }
                if let (Some(bytes), Some(window)) = (
                    values.get("videoDeliveredWindowBytes"),
                    values.get("videoFeedbackWindowMs").filter(|ms| **ms > 0.0),
                ) {
                    push(&mut self.delivered, bytes * 8.0 / window / 1_000.0);
                }
                self.mark(at_ms);
            }
            // The legacy Windows host logs each rate decision: what reached
            // the viewer and the bitrate it settled at.
            (EngineKind::Host, "SNV1_ADAPT") => {
                if let Some(current) = values.get("currentMbps").filter(|mbps| **mbps > 0.0) {
                    push(&mut self.budget, *current);
                }
                if let Some(delivered) = values.get("deliveredMbps").filter(|mbps| **mbps > 0.0) {
                    push(&mut self.delivered, *delivered);
                }
                self.mark(at_ms);
            }
            // Rate decisions are logged only when something changes, so the
            // legacy host's regular stats lines tell how long it streamed.
            (EngineKind::Host, source)
                if source.starts_with("SNU1") || source.starts_with("SNV1") =>
            {
                self.mark(at_ms);
            }
            _ => {}
        }
    }

    fn mark(&mut self, at_ms: u64) {
        self.first_at_ms.get_or_insert(at_ms);
        self.last_at_ms = Some(at_ms);
    }

    pub(crate) fn summary(&self, ceiling_kbps: u32, kind: EngineKind) -> SessionQuality {
        SessionQuality {
            rtt_ms: median(&self.rtt),
            fps: median(&self.fps),
            delivered_mbps: median(&self.delivered),
            budget_mbps: median(&self.budget),
            ceiling_mbps: (kind == EngineKind::Host && ceiling_kbps > 0)
                .then(|| f64::from(ceiling_kbps) / 1_000.0),
            seconds: self
                .first_at_ms
                .zip(self.last_at_ms)
                .map_or(0, |(first, last)| last.saturating_sub(first) / 1_000),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn values(pairs: &[(&str, f64)]) -> BTreeMap<String, f64> {
        pairs.iter().map(|(k, v)| ((*k).to_owned(), *v)).collect()
    }

    #[test]
    fn the_viewer_keeps_the_median_round_trip_and_frame_rate() {
        let mut tracker = QualityTracker::default();
        for (second, rtt) in (0_u32..).zip([4.0, 5.0, 300.0, 6.0, 5.0]) {
            let at = 1_000 * u64::from(second + 1);
            tracker.observe(
                EngineKind::Client,
                "SNV2_CONTROL_TIMING",
                &values(&[("appRttMs", rtt)]),
                at,
            );
            tracker.observe(
                EngineKind::Client,
                "SNV2_TRANSPORT_HEALTH",
                &values(&[("completed", 60.0 * f64::from(second + 1))]),
                at,
            );
        }
        // A long gap (a reconnect) is not a frame rate.
        tracker.observe(
            EngineKind::Client,
            "SNV2_TRANSPORT_HEALTH",
            &values(&[("completed", 2_000.0)]),
            60_000,
        );
        let summary = tracker.summary(25_000, EngineKind::Client);
        assert_eq!(summary.rtt_ms, Some(5.0));
        assert_eq!(summary.fps, Some(60.0));
        assert_eq!(summary.ceiling_mbps, None);
        assert_eq!(summary.seconds, 59);
    }

    #[test]
    fn the_legacy_pair_reports_round_trip_and_rate_but_not_screen_driven_frames() {
        let mut viewer = QualityTracker::default();
        for (second, rtt) in (0_u32..).zip([12.0, 13.0, 69.0, 12.5, 12.0]) {
            let at = 1_000 * u64::from(second + 1);
            viewer.observe(
                EngineKind::Client,
                "SNINPUT_TIMING",
                &values(&[("appRttMs", rtt)]),
                at,
            );
            viewer.observe(
                EngineKind::Client,
                "SNV1_RENDER_STATS",
                &values(&[("rendered", 3.0)]),
                at,
            );
        }
        let summary = viewer.summary(17_000, EngineKind::Client);
        assert_eq!(summary.rtt_ms, Some(12.5));
        assert_eq!(summary.fps, None);
        assert_eq!(summary.seconds, 4);

        let mut host = QualityTracker::default();
        host.observe(
            EngineKind::Host,
            "SNU1_STATS",
            &values(&[("sent", 1.0)]),
            1_000,
        );
        host.observe(
            EngineKind::Host,
            "SNV1_ADAPT",
            &values(&[("currentMbps", 14.0), ("deliveredMbps", 13.0)]),
            5_000,
        );
        host.observe(
            EngineKind::Host,
            "SNV1_ADAPT",
            &values(&[("currentMbps", 16.0), ("deliveredMbps", 0.0)]),
            9_000,
        );
        host.observe(
            EngineKind::Host,
            "SNU1_STATS",
            &values(&[("sent", 2.0)]),
            31_000,
        );
        let summary = host.summary(17_000, EngineKind::Host);
        assert_eq!(summary.budget_mbps, Some(15.0));
        assert_eq!(summary.delivered_mbps, Some(13.0));
        assert_eq!(summary.ceiling_mbps, Some(17.0));
        assert_eq!(summary.seconds, 30);
    }

    #[test]
    fn the_host_keeps_delivery_and_where_rate_control_settled() {
        let mut tracker = QualityTracker::default();
        for at in [1_000, 2_000, 3_000] {
            tracker.observe(
                EngineKind::Host,
                "SNV2_TRANSPORT_HEALTH",
                &values(&[
                    ("ready", 1.0),
                    ("videoBudgetBps", 30_000_000.0),
                    ("videoDeliveredWindowBytes", 3_000_000.0),
                    ("videoFeedbackWindowMs", 1_000.0),
                ]),
                at,
            );
        }
        // Not ready yet: ignored.
        tracker.observe(
            EngineKind::Host,
            "SNV2_TRANSPORT_HEALTH",
            &values(&[("ready", 0.0), ("videoBudgetBps", 1.0)]),
            4_000,
        );
        let summary = tracker.summary(30_000, EngineKind::Host);
        assert_eq!(summary.budget_mbps, Some(30.0));
        assert_eq!(summary.delivered_mbps, Some(24.0));
        assert_eq!(summary.ceiling_mbps, Some(30.0));
        assert_eq!(summary.rtt_ms, None);
    }
}
