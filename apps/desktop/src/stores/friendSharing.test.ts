import { get } from 'svelte/store';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({
  api: { incomingFriendSharing: vi.fn(), declineFriendSharing: vi.fn(), joinFriendSharing: vi.fn() },
  startFriend: vi.fn(),
  begin: vi.fn(),
  startGuest: vi.fn(),
  shutdown: vi.fn(),
  offline: vi.fn()
}));
vi.mock('./session', async () => {
  const { writable } = await import('svelte/store');
  const store = writable({ mode: 'cloud' });
  return { session: { subscribe: store.subscribe, client: () => mocks.api, startFriend: mocks.startFriend } };
});
vi.mock('./connection', async () => {
  const { writable } = await import('svelte/store');
  const store = writable({ session: null });
  return { connection: { subscribe: store.subscribe, begin: mocks.begin } };
});
vi.mock('./presence', async () => {
  const { writable } = await import('svelte/store');
  const store = writable({ deviceId: 'my-client', routeAddress: '10.0.0.2' });
  return { presence: { subscribe: store.subscribe, startGuest: mocks.startGuest } };
});
vi.mock('./host', async () => {
  const { writable } = await import('svelte/store');
  const store = writable({ online: true, busy: false });
  return { host: { subscribe: store.subscribe, offline: mocks.offline } };
});
vi.mock('./sharing', () => ({ sharing: { shutdown: mocks.shutdown } }));

import { createFriendSharingStore } from './friendSharing';

const invitation = { id: 'inv-1', sharingId: 'group-1', ownerName: 'Lan', hostName: 'Office PC', createdAt: 1 };

beforeEach(() => {
  mocks.api.incomingFriendSharing.mockResolvedValue([invitation]);
  mocks.api.declineFriendSharing.mockResolvedValue(undefined);
  mocks.shutdown.mockResolvedValue(undefined);
  mocks.offline.mockResolvedValue(undefined);
});
afterEach(() => { vi.clearAllMocks(); });

it('lists invitations and forgets one after declining', async () => {
  const store = createFriendSharingStore();
  await store.refresh();
  expect(get(store).invitations).toEqual([invitation]);
  await store.decline(invitation);
  expect(mocks.api.declineFriendSharing).toHaveBeenCalledWith('inv-1');
  expect(get(store).invitations).toEqual([]);
});

it('joins with this computer like a friend connection and stops hosting first', async () => {
  const session = { id: 'session-1', status: 'accepted', sharingId: 'group-1', accessMode: 'view-only' };
  mocks.startFriend.mockImplementation(async (connect: (client: typeof mocks.api) => Promise<unknown>, prepare: () => Promise<void>) => {
    await connect(mocks.api);
    await prepare();
    return { deviceId: 'temp-device', session, hostName: 'Office PC', accessToken: 't', accessExpiresAt: 2 };
  });
  mocks.api.joinFriendSharing.mockResolvedValue({});
  const store = createFriendSharingStore();
  await store.join(invitation);
  expect(mocks.api.joinFriendSharing).toHaveBeenCalledWith('inv-1', 'my-client');
  expect(mocks.shutdown).toHaveBeenCalled();
  expect(mocks.offline).toHaveBeenCalled();
  expect(mocks.startGuest).toHaveBeenCalledWith('temp-device', '10.0.0.2');
  expect(mocks.begin).toHaveBeenCalledWith(session);
  expect(get(store).busyId).toBeNull();
});
