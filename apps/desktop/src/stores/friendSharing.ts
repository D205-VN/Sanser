import { get, writable } from 'svelte/store';
import type { IncomingFriendSharing } from '../lib/types';
import { connection } from './connection';
import { host } from './host';
import { presence } from './presence';
import { session } from './session';
import { sharing } from './sharing';

export interface FriendSharingState {
  invitations: IncomingFriendSharing[];
  busyId: string | null;
}

const POLL_MS = 10_000;

/** Screen sharing invitations from friends, checked while signed in. */
export function createFriendSharingStore() {
  const store = writable<FriendSharingState>({ invitations: [], busyId: null });
  let timer: ReturnType<typeof setInterval> | undefined;
  let generation = 0;

  async function refresh(): Promise<void> {
    const api = session.client(); const epoch = generation;
    if (!api || get(session).mode !== 'cloud') return;
    try {
      const invitations = await api.incomingFriendSharing();
      if (epoch === generation) store.update((state) => ({ ...state, invitations }));
    } catch { /* an older server has no friend invitations */ }
  }

  return {
    subscribe: store.subscribe,
    refresh,
    start(): void {
      if (timer) return;
      void refresh();
      timer = setInterval(() => { void refresh(); }, POLL_MS);
    },
    stop(): void {
      ++generation;
      if (timer) clearInterval(timer);
      timer = undefined;
      store.set({ invitations: [], busyId: null });
    },
    async decline(invitation: IncomingFriendSharing): Promise<void> {
      const api = session.client();
      if (!api) return;
      store.update((state) => ({ ...state, busyId: invitation.id }));
      try {
        await api.declineFriendSharing(invitation.id);
        store.update((state) => ({ ...state, invitations: state.invitations.filter((item) => item.id !== invitation.id) }));
      } finally {
        store.update((state) => ({ ...state, busyId: null }));
      }
    },
    /** Joins with this computer. Like a friend connection, the app holds only
     *  that session's token until it ends, then the account comes back. */
    async join(invitation: IncomingFriendSharing): Promise<void> {
      const requester = get(presence).deviceId;
      const routeAddress = get(presence).routeAddress;
      if (!requester) throw new Error('This computer is not registered with the server yet');
      if (get(connection).session) throw new Error('Disconnect the current session before joining');
      store.update((state) => ({ ...state, busyId: invitation.id }));
      try {
        const result = await session.startFriend(
          (client) => client.joinFriendSharing(invitation.id, requester),
          async () => {
            await sharing.shutdown().catch(() => undefined);
            if (get(host).online || get(host).busy) await host.offline().catch(() => undefined);
          }
        );
        ++generation;
        if (timer) clearInterval(timer);
        timer = undefined;
        store.set({ invitations: [], busyId: null });
        presence.startGuest(result.deviceId, routeAddress);
        connection.begin(result.session);
      } finally {
        store.update((state) => ({ ...state, busyId: null }));
      }
    }
  };
}

export const friendSharing = createFriendSharingStore();
