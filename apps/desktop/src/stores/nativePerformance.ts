import { writable } from 'svelte/store';
import type { DirectRouteHealth } from './diagnostics';
import type { SessionQuality } from '../lib/sessionQuality';

export interface NativeMetric {
  latestMs: number;
  p50Ms: number;
  p95Ms: number;
  maxMs: number;
  samples: number;
  updatedAtMs: number;
  source: string;
}
export interface NativeAudioCounter {
  latest: number;
  delta: number | null;
  intervalMs: number | null;
  observedIncrease: number;
  observedDurationMs: number;
  resets: number;
  samples: number;
  updatedAtMs: number;
  source: string;
}
export interface NativePerformanceUpdate {
  reportId: string;
  sessionId?: string | null;
  routeHealth?: DirectRouteHealth | null;
  kind: 'client' | 'host' | 'localServer';
  wireProtocol: 'legacy' | 'snv2';
  route: 'direct' | 'relay';
  relayTransport: 'udp' | 'wss' | null;
  startedAtMs: number;
  ended: boolean;
  performance: { metrics: Record<string, NativeMetric>; audio?: { counters: Record<string, NativeAudioCounter> } };
  findings: string[];
  /** What the run achieved so far; sent to the server when it ends. */
  quality?: SessionQuality;
}

const store = writable<Partial<Record<'client' | 'host', NativePerformanceUpdate>>>({});
export const nativePerformance = {
  subscribe: store.subscribe,
  update(next: NativePerformanceUpdate): void {
    const kind = next.kind;
    if (kind !== 'client' && kind !== 'host') return;
    store.update((current) => {
      const previous = current[kind];
      // A finishing previous process must not overwrite a newer launch. Host
      // and client are independent when sharing and viewing simultaneously.
      if (previous && previous.reportId !== next.reportId && previous.startedAtMs >= next.startedAtMs) return current;
      if (previous?.reportId === next.reportId && previous.ended && !next.ended) return current;
      return { ...current, [kind]: next };
    });
  },
  clear(): void { store.set({}); }
};

export function metricIsFresh(metric: NativeMetric | undefined, now: number): metric is NativeMetric {
  return !!metric && now >= metric.updatedAtMs && now - metric.updatedAtMs <= 5_000;
}

export function audioCounterIsFresh(counter: NativeAudioCounter | undefined, now: number): counter is NativeAudioCounter {
  return !!counter && now >= counter.updatedAtMs && now - counter.updatedAtMs <= 5_000;
}
