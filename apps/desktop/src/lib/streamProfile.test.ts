import { describe, expect, it } from 'vitest';
import { DEFAULT_PREFERENCES } from '../stores/preferences';
import { requestedStreamOf, resolveRequestStream, resolveStreamProfile, resolveStreamSize, sessionStreamChange, usesUltraLowLatency } from './streamProfile';
import { normalizeRequestedStream } from './api';

describe('stream profiles', () => {
  it('uses the requested profile on both endpoints, independently of the saved host profile', () => {
    const stream = { ...DEFAULT_PREFERENCES.stream, fps: 30 as const, bitrateMbps: 5 };
    expect(resolveStreamProfile(stream, 'competitive')).toMatchObject({ resolution: 'auto', fps: 60, bitrateMbps: 25 });
    expect(resolveStreamProfile(stream, 'balanced')).toMatchObject({ resolution: '1080p', fps: 60, bitrateMbps: 20 });
    expect(resolveStreamProfile(stream, 'quality')).toMatchObject({ resolution: '1440p', fps: 60, bitrateMbps: 40 });
    expect(stream.bitrateMbps).toBe(5);
  });
  it('preserves custom values and the requested codec', () => {
    const stream = { ...DEFAULT_PREFERENCES.stream, profile: 'custom' as const, codec: 'hevc' as const, bitrateMbps: 35 };
    expect(resolveStreamProfile(stream)).toEqual(stream);
    expect(resolveStreamProfile(stream, 'quality').codec).toBe('hevc');
  });
  it('preserves a 1920x1200 Windows desktop in Auto without overriding explicit resolution', () => {
    const stream = resolveStreamProfile(DEFAULT_PREFERENCES.stream, 'auto');
    expect(stream).toMatchObject({ resolution: 'auto', fps: 60, bitrateMbps: 25 });
    expect(resolveStreamSize(stream.resolution, 'legacy')).toEqual({ width: 1920, height: 1200 });
    expect(resolveStreamSize(stream.resolution)).toEqual({ width: 1920, height: 1200 });
    expect(resolveStreamSize('1080p', 'legacy')).toEqual({ width: 1920, height: 1080 });
    expect(resolveStreamSize('auto', 'snv2')).toEqual({ width: 1920, height: 1080 });
    expect(resolveStreamSize('1440p', 'legacy')).toEqual({ width: 2560, height: 1440 });
  });
  it('encodes with the viewer\'s Custom values instead of the host\'s own', () => {
    const host = { ...DEFAULT_PREFERENCES.stream, profile: 'custom' as const, resolution: '720p' as const, fps: 30 as const, bitrateMbps: 6 };
    const viewer = { resolution: '1440p' as const, fps: 120 as const, bitrateMbps: 35 };
    expect(resolveRequestStream(host, 'custom', viewer)).toMatchObject(viewer);
    // An older viewer sends nothing: the host's Custom values stay.
    expect(resolveRequestStream(host, 'custom')).toMatchObject({ resolution: '720p', fps: 30, bitrateMbps: 6 });
    // Presets ignore stray values.
    expect(resolveRequestStream(host, 'balanced', viewer)).toMatchObject({ resolution: '1080p', fps: 60, bitrateMbps: 20 });
  });
  it('sends values only for Custom and rejects odd ones from the server', () => {
    const stream = { ...DEFAULT_PREFERENCES.stream, profile: 'custom' as const, resolution: '1080p' as const, fps: 60 as const, bitrateMbps: 25 };
    expect(requestedStreamOf(stream)).toEqual({ resolution: '1080p', fps: 60, bitrateMbps: 25 });
    expect(requestedStreamOf({ ...stream, profile: 'balanced' })).toBeUndefined();
    expect(normalizeRequestedStream({ resolution: '1080p', fps: 75, bitrateMbps: 24.6 })).toEqual({ resolution: '1080p', fps: 60, bitrateMbps: 25 });
    expect(normalizeRequestedStream({ resolution: '8k', fps: 60, bitrateMbps: 20 })).toBeUndefined();
    expect(normalizeRequestedStream({ resolution: '1080p', fps: 60, bitrateMbps: 500 })).toBeUndefined();
    expect(normalizeRequestedStream(null)).toBeUndefined();
  });
});

describe('sessionStreamChange', () => {
  const base = DEFAULT_PREFERENCES.stream;
  it('is null when the running session already uses the settings', () => {
    expect(sessionStreamChange({ ...base, profile: 'quality', codec: 'auto' }, { qualityProfile: 'quality', requestedCodec: 'auto' })).toBeNull();
    const custom = { ...base, profile: 'custom' as const, codec: 'h264' as const, resolution: '720p' as const, fps: 30 as const, bitrateMbps: 9 };
    expect(sessionStreamChange(custom, { qualityProfile: 'custom', requestedCodec: 'h264', requestedStream: { resolution: '720p', fps: 30, bitrateMbps: 9 } })).toBeNull();
  });

  it('asks for a preset picked while connected', () => {
    expect(sessionStreamChange({ ...base, profile: 'quality', codec: 'auto' }, { qualityProfile: 'custom', requestedCodec: 'auto', requestedStream: { resolution: '720p', fps: 30, bitrateMbps: 9 } }))
      .toEqual({ qualityProfile: 'quality', requestedCodec: 'auto', ultraLowLatency: false });
  });

  it('carries new Custom values and codec changes', () => {
    const custom = { ...base, profile: 'custom' as const, codec: 'h264' as const, resolution: '1080p' as const, fps: 60 as const, bitrateMbps: 15 };
    expect(sessionStreamChange(custom, { qualityProfile: 'custom', requestedCodec: 'h264', requestedStream: { resolution: '1080p', fps: 60, bitrateMbps: 9 } }))
      .toEqual({ qualityProfile: 'custom', requestedCodec: 'h264', requestedStream: { resolution: '1080p', fps: 60, bitrateMbps: 15 }, ultraLowLatency: false });
    expect(sessionStreamChange({ ...base, profile: 'balanced', codec: 'hevc' }, { qualityProfile: 'balanced', requestedCodec: 'h264' }))
      .toEqual({ qualityProfile: 'balanced', requestedCodec: 'hevc', ultraLowLatency: false });
  });

  it('treats ultra low latency as its own switch that works with a lower Custom bitrate', () => {
    const slow = { ...base, profile: 'custom' as const, resolution: '720p' as const, fps: 30 as const, bitrateMbps: 6, ultraLowLatency: true };
    const running = { qualityProfile: 'custom' as const, requestedCodec: 'auto' as const, requestedStream: { resolution: '720p' as const, fps: 30 as const, bitrateMbps: 6 } };
    expect(sessionStreamChange(slow, running)).toEqual({ ...running, ultraLowLatency: true });
    expect(sessionStreamChange(slow, { ...running, ultraLowLatency: true })).toBeNull();
    expect(usesUltraLowLatency('custom', true)).toBe(true);
    expect(usesUltraLowLatency('balanced', undefined)).toBe(false);
    expect(usesUltraLowLatency('competitive', false)).toBe(true);
  });
});
