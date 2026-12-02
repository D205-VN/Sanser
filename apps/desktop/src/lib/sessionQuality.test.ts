import { describe, expect, it, vi } from 'vitest';
import type { ApiClient } from './api';
import { normalizeSessionQuality } from './api';
import { reportSessionQuality } from './sessionQuality';
import { lastSessionQuality } from './streamAdvisor';

function fakeClient() {
  const reportSessionQuality = vi.fn<ApiClient['reportSessionQuality']>().mockResolvedValue(undefined);
  return { client: { reportSessionQuality } as unknown as ApiClient, reportSessionQuality };
}

const quality = { rttMs: 4, fps: 60, deliveredMbps: 22, budgetMbps: 24, ceilingMbps: 25, seconds: 120 };

describe('session quality', () => {
  it('sends each side only its own numbers, once, when the run ends', async () => {
    const { client, reportSessionQuality: send } = fakeClient();
    const viewer = { reportId: 'r1', sessionId: 's1', kind: 'client' as const, ended: true, quality };
    expect(await reportSessionQuality(viewer, client, 'viewer-id')).toBe(true);
    expect(send).toHaveBeenLastCalledWith('s1', { deviceId: 'viewer-id', seconds: 120, rttMs: 4, fps: 60 });
    expect(await reportSessionQuality(viewer, client, 'viewer-id')).toBe(false);
    await reportSessionQuality({ ...viewer, reportId: 'r2', kind: 'host' }, client, 'host-id');
    expect(send).toHaveBeenLastCalledWith('s1', { deviceId: 'host-id', seconds: 120, deliveredMbps: 22, budgetMbps: 24, ceilingMbps: 25 });
    expect(send).toHaveBeenCalledTimes(2);
  });

  it('skips running, short or anonymous runs', async () => {
    const { client, reportSessionQuality: send } = fakeClient();
    const base = { sessionId: 's1', kind: 'client' as const, quality };
    await reportSessionQuality({ ...base, reportId: 'a', ended: false }, client, 'd');
    await reportSessionQuality({ ...base, reportId: 'b', ended: true, quality: { ...quality, seconds: 5 } }, client, 'd');
    await reportSessionQuality({ ...base, reportId: 'c', ended: true, sessionId: null }, client, 'd');
    await reportSessionQuality({ ...base, reportId: 'd', ended: true }, client, null);
    expect(send).not.toHaveBeenCalled();
  });

  it('reads history quality defensively and picks the last session on the route', () => {
    expect(normalizeSessionQuality({ rttMs: 3.5, fps: 'x', budgetMbps: -1, seconds: 60 })).toEqual({ rttMs: 3.5, seconds: 60 });
    expect(normalizeSessionQuality({ rttMs: 3 })).toBeUndefined();
    expect(normalizeSessionQuality(null)).toBeUndefined();
    const items = [
      { route: 'relay' as const, quality: { seconds: 30, budgetMbps: 9 } },
      { route: 'direct' as const },
      { route: 'direct' as const, quality: { seconds: 300, budgetMbps: 25 } }
    ];
    expect(lastSessionQuality(items, 'direct')).toEqual({ seconds: 300, budgetMbps: 25 });
    expect(lastSessionQuality(items, 'unknown')).toBeUndefined();
  });
});
