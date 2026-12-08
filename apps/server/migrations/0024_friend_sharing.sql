-- A friend invited to watch a multi-viewer sharing group. The friend lives in
-- another account, so accepting builds a temporary device and a scoped token
-- inside the owner's account (as a friend connection does) and only then
-- takes a viewer seat in sharing_members.
CREATE TABLE sharing_friend_invites (
    id TEXT PRIMARY KEY,
    sharing_id TEXT NOT NULL REFERENCES sharing_groups(id) ON DELETE CASCADE,
    owner_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    friend_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK (state IN ('invited', 'accepted', 'declined', 'removed')),
    member_id TEXT,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    CHECK (owner_user_id <> friend_user_id)
);
-- One open invitation per friend and group.
CREATE UNIQUE INDEX sharing_friend_invites_open
    ON sharing_friend_invites(sharing_id, friend_user_id)
    WHERE state IN ('invited', 'accepted');
CREATE INDEX sharing_friend_invites_friend ON sharing_friend_invites(friend_user_id, state);
