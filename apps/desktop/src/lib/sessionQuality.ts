import type { ApiClient } from './api';

/** What a session achieved, measured by the engine over the real route. */
export interface SessionQuality {
  rttMs?: number;
  fps?: number;
  deliveredMbps?: number;
  budgetMbps?: number;
  ceilingMbps?: number;
  seconds: number;
}

/** Shorter sessions say too little about the route to be worth keeping. */
export const QUALITY_MIN_SECONDS = 20;

interface EndedReport {
  reportId: string;
  sessionId?: string | null;
  kind: 'client' | 'host' | 'localServer';
  ended: boolean;
  quality?: SessionQuality;
}

const sent = new Set<string>();

/**
 * Sends the final quality of one engine run to the server, once. The viewer
 * sends its round trip and frame rate, the host its delivery and rate; the
 * server keeps only each side's own fields. Failures are ignored: this only
 * makes later stream suggestions better.
 */
export async function reportSessionQuality(
  update: EndedReport,
  client: ApiClient | null,
  deviceId: string | null
): Promise<boolean> {
  const quality = update.quality;
  if (!update.ended || !update.sessionId || !client || !deviceId || !quality) return false;
  if (update.kind !== 'client' && update.kind !== 'host') return false;
  if (quality.seconds < QUALITY_MIN_SECONDS || sent.has(update.reportId)) return false;
  sent.add(update.reportId);
  const body: SessionQuality & { deviceId: string } = { deviceId, seconds: quality.seconds };
  if (update.kind === 'client') {
    if (quality.rttMs !== undefined) body.rttMs = quality.rttMs;
    if (quality.fps !== undefined) body.fps = quality.fps;
  } else {
    if (quality.deliveredMbps !== undefined) body.deliveredMbps = quality.deliveredMbps;
    if (quality.budgetMbps !== undefined) body.budgetMbps = quality.budgetMbps;
    if (quality.ceilingMbps !== undefined) body.ceilingMbps = quality.ceilingMbps;
  }
  try {
    await client.reportSessionQuality(update.sessionId, body);
    return true;
  } catch {
    return false;
  }
}
