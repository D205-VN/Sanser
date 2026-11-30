# Friends

Friends let two Sanser accounts use each other's computers. Before this,
another account could only join with a one-time guest code.

## How it works

1. **Friend code.** Every account has an 8-character code (`ABCD-2345`). The
   characters 0, 1, I and O are never used. The code is created the first
   time the Friends page opens. **New code** replaces it, and existing
   friends are kept. The code tells nothing else about the account. A
   friend sees only your display name.
2. **Request.** One person enters the other's code and the other accepts.
   If both enter each other's code, the second entry accepts. Declining,
   cancelling and removing all use the same call. Each account may have 200
   friends and requests in total. Code lookups are limited to 20 per account
   every 10 minutes.
3. **Sharing.** For each friend, the owner sets each of their host computers
   to **Not shared**, **View only** or **View and control**. Nothing is
   shared by default.
4. **Connecting.** The friend sees the shared computers with their online
   state and clicks **Connect**. The owner's computer shows
   **Friend: name** and must accept, as it does for a guest. The control
   checkbox starts from the shared level, and the owner can change it before
   accepting. An unanswered request expires after two minutes.

## What a friend cannot do

A friend cannot see the owner's other computers, history, recordings, exam
rooms or settings, and cannot rename or delete anything. The token a friend
connects with works only for that one session and its temporary device. It
lasts at most 12 hours and stops working as soon as the session ends.

## Taking access away

- Lowering a computer's level (to view-only or not shared) ends the friend's
  current connection to it.
- Removing a friend unshares every computer both ways and ends every
  connection between the two accounts.

## Busy computers

Busy is checked for both computers, in both accounts:

- A computer that a friend is viewing cannot be joined by anyone, and it
  cannot connect elsewhere.
- A computer that is viewing a friend's computer cannot be joined by its own
  account either.

The friend connection lives in the owner's account. The grant stores the
friend's own client record (`friend_device_id`), so the busy check of the
friend's account also finds it. Both computers' records are locked in one
id-ordered statement, so two friends connecting to each other at the same
moment do not deadlock.

## Implementation

The server code is in `apps/server/src/routes/friends.rs`, and migration
`0021` adds the tables.

A friend connection is built from the guest machinery
([guest-access.md](guest-access.md)):

- a `guest_access_grants` row with no code or password, carrying
  `friend_user_id`
- a temporary client device in the owner's account, copied from the friend's
  own client record
- a pending session with `friend = TRUE`
- a scoped token

Because of this, every session, signaling and relay check stays inside one
account, unchanged.

In the desktop app, `session.startFriend` keeps the signed-in account in
memory. While the friend session runs, the app holds only the scoped token.
Before switching, it takes Host and screen sharing offline using the
account's own token. Leaving the session restores the account, and Host comes
back online if it is set to stay online.

On mobile (`apps/mobile/lib/src/friends_screen.dart`), the **Bạn bè** tab
does the same: code, requests, sharing and connecting. While a friend
session runs, `MobileController.friendSession` holds the scoped token and
temporary device. Session calls use them; device lists and the phone's own
heartbeat keep the account token.
