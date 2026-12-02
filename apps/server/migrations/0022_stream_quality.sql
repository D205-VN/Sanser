-- A requester on the Custom profile sends its resolution, frame rate and
-- bitrate, so the host encodes what the viewer chose instead of the host's
-- own Custom values. NULL for every other profile.
ALTER TABLE connection_sessions
  ADD COLUMN requested_resolution TEXT
    CHECK (requested_resolution IN ('auto', '720p', '1080p', '1440p', '2160p')),
  ADD COLUMN requested_fps INTEGER CHECK (requested_fps BETWEEN 30 AND 120),
  ADD COLUMN requested_bitrate_mbps INTEGER CHECK (requested_bitrate_mbps BETWEEN 1 AND 200);

-- What a session achieved, reported by each side when it ends: the viewer's
-- median control round trip and frame rate over the real path, the host's
-- median delivered rate, where its rate control settled and its ceiling.
-- The stream settings advisor learns from these instead of guessing.
ALTER TABLE connection_sessions
  ADD COLUMN quality_rtt_ms REAL CHECK (quality_rtt_ms BETWEEN 0 AND 5000),
  ADD COLUMN quality_fps REAL CHECK (quality_fps BETWEEN 0 AND 240),
  ADD COLUMN quality_delivered_mbps REAL CHECK (quality_delivered_mbps BETWEEN 0 AND 1000),
  ADD COLUMN quality_budget_mbps REAL CHECK (quality_budget_mbps BETWEEN 0 AND 1000),
  ADD COLUMN quality_ceiling_mbps REAL CHECK (quality_ceiling_mbps BETWEEN 0 AND 1000),
  ADD COLUMN quality_seconds INTEGER CHECK (quality_seconds >= 0);
