import type { Preferences, QualityProfile, RequestedStream } from './types';

/** Shared encoder/client defaults for the profile carried by a session request. */
export function resolveStreamProfile(stream: Preferences['stream'], profile: QualityProfile = stream.profile): Preferences['stream'] {
  switch (profile) {
    case 'competitive': return { ...stream, profile, resolution: 'auto', fps: 60, bitrateMbps: 25 };
    case 'balanced': return { ...stream, profile, resolution: '1080p', fps: 60, bitrateMbps: 20 };
    case 'quality': return { ...stream, profile, resolution: '1440p', fps: 60, bitrateMbps: 40 };
    case 'auto': return { ...stream, profile, resolution: 'auto', fps: 60, bitrateMbps: 25 };
    case 'custom': return { ...stream, profile };
  }
}

/**
 * What the host encodes for one request. A viewer on Custom sends its own
 * values, so the host uses them instead of its own Custom settings.
 */
export function resolveRequestStream(
  stream: Preferences['stream'],
  profile: QualityProfile = stream.profile,
  requested?: RequestedStream
): Preferences['stream'] {
  const resolved = resolveStreamProfile(stream, profile);
  return profile === 'custom' && requested ? { ...resolved, ...requested } : resolved;
}

/** What a viewer sends with its request: values only for Custom. */
export function requestedStreamOf(stream: Preferences['stream']): RequestedStream | undefined {
  return stream.profile === 'custom' ? { resolution: stream.resolution, fps: stream.fps, bitrateMbps: stream.bitrateMbps } : undefined;
}

/** Legacy Windows capture fits these bounds without upscaling the source. */
export function resolveStreamSize(resolution: Preferences['stream']['resolution'], wireProtocol?: string): { width: number; height: number } {
  switch (resolution) {
    case '720p': return { width: 1280, height: 720 };
    case '1440p': return { width: 2560, height: 1440 };
    case '2160p': return { width: 3840, height: 2160 };
    // Preserve WUXGA desktop text instead of reducing 1920x1200 to 1728x1080.
    // SNV2 uses a fixed output size; keep its existing dimensions.
    case 'auto': return { width: 1920, height: wireProtocol === 'snv2' ? 1080 : 1200 };
    default: return { width: 1920, height: 1080 };
  }
}
