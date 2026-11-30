import type { Device, Friend } from './types';

/** What a friend may do on one of your computers. */
export type ShareLevel = 'none' | 'view' | 'control';

/** Accepts `ABCD-2345`, `abcd 2345` or `ABCD2345`; 0, 1, I and O are never used. */
export function normalizeFriendCode(value: string): string | null {
  const code = value.replace(/[\s-]/g, '').toUpperCase();
  return /^[2-9A-HJ-NP-Z]{8}$/.test(code) ? code : null;
}

export function shareLevel(friend: Friend, hostDeviceId: string): ShareLevel {
  const share = friend.shared.find((item) => item.hostDeviceId === hostDeviceId);
  return share ? (share.allowControl ? 'control' : 'view') : 'none';
}

/** The computers you can share: each computer's host record, by name. */
export function shareableComputers(devices: Device[]): Device[] {
  return devices
    .filter((device) => device.deviceRole !== 'client')
    .sort((left, right) => left.name.localeCompare(right.name));
}

/** Requests waiting for your answer first, then friends, then your own requests. */
export function sortFriends(friends: Friend[]): Friend[] {
  const order: Record<Friend['state'], number> = { incoming: 0, accepted: 1, outgoing: 2 };
  return [...friends].sort((left, right) => order[left.state] - order[right.state] || left.name.localeCompare(right.name));
}
