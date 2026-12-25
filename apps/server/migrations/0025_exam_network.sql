-- Exam mode can also cut student computers off the internet. Only the Sanser
-- server, the local network and DNS stay reachable. Each student computer
-- reports how the cut is enforced (firewall, proxy or not at all), so the
-- supervisor sees a computer where it could not be applied.
ALTER TABLE exam_rooms
    ADD COLUMN block_network BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE exam_members
    ADD COLUMN network_mode TEXT;
