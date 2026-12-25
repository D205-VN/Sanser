import type { Device, Friend, SharedRegion } from './types';

/** What a friend may do on one of your computers. */
export type ShareLevel = 'none' | 'view' | 'control';

export const REGION_SCALE = 10_000;
export const MIN_REGION_SPAN = 500;

export interface RegionPreset {
  id: string;
  labelKey: string;
  region: SharedRegion | null;
}

export const SHARED_REGION_PRESETS: RegionPreset[] = [
  { id: 'full', labelKey: 'Full screen', region: null },
  { id: 'left', labelKey: 'Left half', region: { x: 0, y: 0, width: 5_000, height: 10_000, label: 'Left half' } },
  { id: 'right', labelKey: 'Right half', region: { x: 5_000, y: 0, width: 5_000, height: 10_000, label: 'Right half' } },
  { id: 'top', labelKey: 'Top half', region: { x: 0, y: 0, width: 10_000, height: 5_000, label: 'Top half' } },
  { id: 'bottom', labelKey: 'Bottom half', region: { x: 0, y: 5_000, width: 10_000, height: 5_000, label: 'Bottom half' } },
  { id: 'center', labelKey: 'Center workspace', region: { x: 1_500, y: 1_000, width: 7_000, height: 8_000, label: 'Center workspace' } }
];

/** Validates and clamps a 0..10000 region; full screen collapses to null. */
export function normalizeSharedRegion(raw: Partial<SharedRegion> | null | undefined): SharedRegion | null {
  if (!raw) return null;
  const { x, y, width, height } = raw;
  if (typeof x !== 'number' || typeof y !== 'number' || typeof width !== 'number' || typeof height !== 'number') return null;
  if (![x, y, width, height].every(Number.isFinite)) return null;
  const nx = Math.max(0, Math.min(REGION_SCALE - MIN_REGION_SPAN, Math.round(x)));
  const ny = Math.max(0, Math.min(REGION_SCALE - MIN_REGION_SPAN, Math.round(y)));
  const nw = Math.max(MIN_REGION_SPAN, Math.min(REGION_SCALE - nx, Math.round(width)));
  const nh = Math.max(MIN_REGION_SPAN, Math.min(REGION_SCALE - ny, Math.round(height)));
  if (nx === 0 && ny === 0 && nw === REGION_SCALE && nh === REGION_SCALE) return null;
  const label = typeof raw.label === 'string' ? raw.label.trim().slice(0, 80) : '';
  return label ? { x: nx, y: ny, width: nw, height: nh, label } : { x: nx, y: ny, width: nw, height: nh };
}

export function sharedRegion(friend: Friend, hostDeviceId: string): SharedRegion | null {
  const share = friend.shared.find((item) => item.hostDeviceId === hostDeviceId);
  return normalizeSharedRegion(share?.sharedRegion);
}

export function regionSummary(region: SharedRegion): string {
  const wPct = Math.round(region.width / 100);
  const hPct = Math.round(region.height / 100);
  return region.label ? `${region.label} (${wPct}%×${hPct}%)` : `${wPct}%×${hPct}%`;
}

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
