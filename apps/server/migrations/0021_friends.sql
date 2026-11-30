-- Friends: two accounts that agreed to know each other. An owner then shares
-- chosen host computers with a friend, view-only or with control. A friend
-- connection reuses the guest machinery: a temporary device and a scoped
-- token inside the host account, so every session check stays per account.

-- A short code a person reads to a friend. Created on first use.
ALTER TABLE users ADD COLUMN friend_code TEXT;
CREATE UNIQUE INDEX users_friend_code ON users(friend_code) WHERE friend_code IS NOT NULL;

CREATE TABLE friendships (
    id TEXT PRIMARY KEY,
    requester_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    addressee_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK (state IN ('pending', 'accepted')),
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    accepted_at BIGINT,
    CHECK (requester_user_id <> addressee_user_id)
);
-- One row per pair, whoever asked first.
CREATE UNIQUE INDEX friendships_pair ON friendships(
    LEAST(requester_user_id, addressee_user_id),
    GREATEST(requester_user_id, addressee_user_id)
);
CREATE INDEX friendships_addressee ON friendships(addressee_user_id);

-- Which of the owner's host computers a friend may connect to.
CREATE TABLE friend_device_access (
    owner_user_id TEXT NOT NULL,
    host_device_id TEXT NOT NULL,
    friend_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    allow_control BOOLEAN NOT NULL DEFAULT FALSE,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    PRIMARY KEY (host_device_id, friend_user_id),
    FOREIGN KEY (host_device_id, owner_user_id) REFERENCES devices(id, user_id) ON DELETE CASCADE
);
CREATE INDEX friend_device_access_friend ON friend_device_access(friend_user_id);

-- A friend connection is a guest grant without a code or password.
ALTER TABLE guest_access_grants ALTER COLUMN code_digest DROP NOT NULL;
ALTER TABLE guest_access_grants ALTER COLUMN password_hash DROP NOT NULL;
ALTER TABLE guest_access_grants ADD COLUMN friend_user_id TEXT;
-- The friend's own client record, so their computer counts as busy too.
ALTER TABLE guest_access_grants ADD COLUMN friend_device_id TEXT;
CREATE INDEX guest_access_grants_friend_device ON guest_access_grants(friend_device_id)
    WHERE friend_device_id IS NOT NULL;
-- Tells the host that the request comes from a friend, not a code.
ALTER TABLE connection_sessions ADD COLUMN friend BOOLEAN NOT NULL DEFAULT FALSE;
