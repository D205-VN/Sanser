-- Exam mode: automatically pause a student computer when AI usage is detected.
ALTER TABLE exam_rooms
    ADD COLUMN auto_pause_ai BOOLEAN NOT NULL DEFAULT TRUE;

-- Friends: an owner can restrict a shared computer to one screen region
-- (JSON {"x","y","width","height","label?"} in 0..10000 normalized display
-- coordinates) so both people work together inside that region only.
ALTER TABLE friend_device_access
    ADD COLUMN region_json TEXT;
ALTER TABLE connection_sessions
    ADD COLUMN shared_region_json TEXT;
