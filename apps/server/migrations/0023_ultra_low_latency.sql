-- The viewer's ultra low latency switch, separate from its quality profile,
-- so it can be combined with any resolution and bitrate. The Competitive
-- profile still implies it.
ALTER TABLE connection_sessions
  ADD COLUMN ultra_low_latency BOOLEAN NOT NULL DEFAULT FALSE;
