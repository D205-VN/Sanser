import { describe, expect, it } from 'vitest';
import { DEFAULT_PREFERENCES } from '../stores/preferences';
import { adviceToPreferences, type StreamAdvice } from './streamAdvisor';

describe('adviceToPreferences', () => {
  const settings: StreamAdvice['settings'] = { resolution: '720p', fps: 60, bitrateMbps: 8, codec: 'h264', networkMode: 'auto' };
  const advice = (extra: Partial<StreamAdvice['settings']>): StreamAdvice => ({ source: 'rules', settings: { ...settings, ...extra }, reasons: [] });

  it('saves ultra low latency next to a lower Custom bitrate', () => {
    const saved = adviceToPreferences(DEFAULT_PREFERENCES, advice({ ultraLowLatency: true }));
    expect(saved.stream).toMatchObject({ profile: 'custom', bitrateMbps: 8, ultraLowLatency: true });
    expect(adviceToPreferences(saved, advice({ ultraLowLatency: false })).stream.ultraLowLatency).toBe(false);
  });

  it('keeps the current switch when an older server says nothing about it', () => {
    const on = { ...DEFAULT_PREFERENCES, stream: { ...DEFAULT_PREFERENCES.stream, ultraLowLatency: true } };
    expect(adviceToPreferences(on, advice({})).stream.ultraLowLatency).toBe(true);
  });
});
