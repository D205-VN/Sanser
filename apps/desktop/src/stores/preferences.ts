import { get, writable } from 'svelte/store';
import { loadNativePreferences, saveNativePreferences } from '../lib/platform';
import { normalizeServerUrl } from '../lib/api';
import type { BlockedApp, NetworkMode, Preferences, QualityProfile, VideoCodec } from '../lib/types';

const STORAGE_KEY = 'sanser.preferences.v2';
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export const CONFIGURED_SERVER_URL = (import.meta.env.VITE_SANSER_SERVER_URL as string | undefined)?.trim() ?? '';

export const DEFAULT_PREFERENCES: Preferences = {
  schemaVersion: 2,
  serverUrl: CONFIGURED_SERVER_URL,
  customServer: false,
  networkMode: 'auto',
  stream: {
    profile: 'auto',
    codec: 'auto',
    resolution: 'auto',
    fps: 60,
    bitrateMbps: 20,
    ultraLowLatency: false
  },
  host: {
    autoOnline: false,
    autoAcceptOwnDevices: false,
    directUdpPort: 50_000,
    audioEnabled: true,
    inputEnabled: true,
    clipboardEnabled: false,
    privacyScreen: false,
    privacyBlockInput: false,
    wakeOnLan: false,
    allowRecording: true,
    blockedApps: []
  },
  input: {
    mouseMode: 'auto',
    pollingRate: 120,
    releaseShortcut: 'Control+Option+Escape',
    gamepadEnabled: false
  },
  locale: 'vi',
  startMinimized: false,
  diagnosticsEnabled: true,
  pinnedDeviceIds: [],
  trustedDeviceIds: []
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function pickString(value: unknown, fallback: string): string {
  return typeof value === 'string' && value.trim() ? value.trim() : fallback;
}

function pickBoolean(value: unknown, fallback: boolean): boolean {
  return typeof value === 'boolean' ? value : fallback;
}

function pickNumber(value: unknown, fallback: number, min: number, max: number): number {
  return typeof value === 'number' && Number.isFinite(value) && value >= min && value <= max ? value : fallback;
}

function networkMode(value: unknown): NetworkMode {
  if (value === 'direct' || value === 'relay') return value;
  // Sanser 1.x exposed Tailscale as a route. v2 owns route selection itself.
  return 'auto';
}

function qualityProfile(value: unknown): QualityProfile {
  if (value === 'competitive' || value === 'balanced' || value === 'quality' || value === 'custom') return value;
  if (value === 'tailscale' || value === 'internet') return 'balanced';
  return 'auto';
}

function codec(value: unknown): VideoCodec {
  return value === 'h264' || value === 'hevc' ? value : 'auto';
}

function stringArray(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return [...new Set(value.filter((item): item is string => typeof item === 'string' && item.length > 0))].slice(0, 200);
}

/** Same rules as the engine: 1-255 characters, no path or control characters. */
export function validBlockedAppId(id: string): boolean {
  const value = id.trim();
  // eslint-disable-next-line no-control-regex
  return value.length > 0 && value.length <= 255 && !/[\u0000-\u001f\u007f/\\:*?"<>|]/.test(value);
}

function blockedAppArray(value: unknown): BlockedApp[] {
  if (!Array.isArray(value)) return [];
  const seen = new Set<string>();
  const apps: BlockedApp[] = [];
  for (const item of value) {
    if (!item || typeof item !== 'object') continue;
    const { id, name } = item as Record<string, unknown>;
    if (typeof id !== 'string' || !validBlockedAppId(id) || seen.has(id.trim().toLowerCase())) continue;
    seen.add(id.trim().toLowerCase());
    apps.push({ id: id.trim(), name: typeof name === 'string' && name.trim() ? name.trim().slice(0, 80) : id.trim() });
    if (apps.length === 64) break;
  }
  return apps;
}

function deviceIdArray(value: unknown): string[] {
  return stringArray(value).filter((item) => UUID_PATTERN.test(item));
}

export function migratePreferences(
  value: unknown,
  configuredServerUrl = CONFIGURED_SERVER_URL
): Preferences {
  const defaultServerUrl = configuredServerUrl.trim();
  const defaults = structuredClone(DEFAULT_PREFERENCES);
  defaults.serverUrl = defaultServerUrl;
  if (!isRecord(value)) return defaults;
  let customServerUrl = '';
  if (value.customServer === true) {
    try { customServerUrl = normalizeServerUrl(pickString(value.serverUrl, '')); }
    catch { /* Invalid overrides fall back to the application default. */ }
  }

  const stream = isRecord(value.stream) ? value.stream : value;
  const host = isRecord(value.host) ? value.host : {};
  const input = isRecord(value.input) ? value.input : {};
  const oldNetwork = value.networkMode ?? value.network_mode ?? value.networkProfile;
  const oldQuality = stream.profile ?? value.qualityProfile ?? value.profile;
  const fpsValue = pickNumber(stream.fps, DEFAULT_PREFERENCES.stream.fps, 30, 120);
  const polling = pickNumber(input.pollingRate, DEFAULT_PREFERENCES.input.pollingRate, 60, 240);

  return {
    schemaVersion: 2,
    // Only an explicit user selection overrides the packaged default. Old
    // preferences must not silently switch an account to a different server.
    serverUrl: customServerUrl || defaultServerUrl || pickString(value.serverUrl ?? value.server_url, defaults.serverUrl),
    customServer: customServerUrl.length > 0,
    networkMode: networkMode(oldNetwork),
    stream: {
      profile: qualityProfile(oldQuality),
      codec: codec(stream.codec ?? value.videoCodec),
      resolution:
        stream.resolution === '720p' ||
        stream.resolution === '1080p' ||
        stream.resolution === '1440p' ||
        stream.resolution === '2160p'
          ? stream.resolution
          : 'auto',
      fps: fpsValue === 30 || fpsValue === 90 || fpsValue === 120 ? fpsValue : 60,
      bitrateMbps: pickNumber(stream.bitrateMbps ?? stream.bitrate, DEFAULT_PREFERENCES.stream.bitrateMbps, 1, 200),
      ultraLowLatency: pickBoolean(stream.ultraLowLatency, DEFAULT_PREFERENCES.stream.ultraLowLatency)
    },
    host: {
      autoOnline: pickBoolean(host.autoOnline, DEFAULT_PREFERENCES.host.autoOnline),
      autoAcceptOwnDevices: pickBoolean(
        host.autoAcceptOwnDevices ?? host.autoAccept,
        DEFAULT_PREFERENCES.host.autoAcceptOwnDevices
      ),
      directUdpPort: Math.round(
        pickNumber(host.directUdpPort, DEFAULT_PREFERENCES.host.directUdpPort, 1_024, 65_535)
      ),
      audioEnabled: pickBoolean(host.audioEnabled, DEFAULT_PREFERENCES.host.audioEnabled),
      inputEnabled: pickBoolean(host.inputEnabled, DEFAULT_PREFERENCES.host.inputEnabled),
      clipboardEnabled: pickBoolean(host.clipboardEnabled, false),
      privacyScreen: pickBoolean(host.privacyScreen, false),
      privacyBlockInput: pickBoolean(host.privacyScreen, false) && pickBoolean(host.privacyBlockInput, false),
      wakeOnLan: pickBoolean(host.wakeOnLan, false),
      allowRecording: pickBoolean(host.allowRecording, true),
      blockedApps: blockedAppArray(host.blockedApps)
    },
    input: {
      mouseMode: input.mouseMode === 'absolute' || input.mouseMode === 'relative' ? input.mouseMode : 'auto',
      pollingRate: polling === 60 || polling === 90 || polling === 240 ? polling : 120,
      releaseShortcut: pickString(input.releaseShortcut, DEFAULT_PREFERENCES.input.releaseShortcut),
      gamepadEnabled: pickBoolean(input.gamepadEnabled, false)
    },
    locale: value.locale === 'en' ? 'en' : 'vi',
    startMinimized: pickBoolean(value.startMinimized, false),
    diagnosticsEnabled: pickBoolean(value.diagnosticsEnabled, true),
    pinnedDeviceIds: stringArray(value.pinnedDeviceIds),
    trustedDeviceIds: deviceIdArray(value.trustedDeviceIds)
  };
}

function readBrowserPreferences(): Preferences | null {
  try {
    const serialized = localStorage.getItem(STORAGE_KEY);
    return serialized ? migratePreferences(JSON.parse(serialized) as unknown) : null;
  } catch {
    return null;
  }
}

function writeBrowserPreferences(preferences: Preferences): void {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(preferences));
  } catch {
    // Native persistence remains authoritative when browser storage is unavailable.
  }
}

function createPreferencesStore() {
  const store = writable<Preferences>(structuredClone(DEFAULT_PREFERENCES));
  let pendingSave = Promise.resolve();
  let persistedValue = get(store);

  return {
    subscribe: store.subscribe,
    async initialize(): Promise<Preferences> {
      let loaded: Preferences | null = null;
      try {
        loaded = await loadNativePreferences();
      } catch {
        // Browser storage remains a valid development fallback; secrets never use it.
      }
      loaded ??= readBrowserPreferences();
      const migrated = migratePreferences(loaded);
      store.set(migrated);
      persistedValue = migrated;
      await this.save(migrated);
      return migrated;
    },
    async save(next?: Preferences): Promise<void> {
      const value = migratePreferences(next ?? get(store));
      store.set(value);
      const operation = pendingSave.then(async () => {
        await saveNativePreferences(value);
        writeBrowserPreferences(value);
        persistedValue = value;
      });
      pendingSave = operation.catch(() => undefined);
      try {
        await operation;
      } catch (error) {
        if (get(store) === value) store.set(persistedValue);
        throw error;
      }
    },
    async patch(update: Partial<Preferences>): Promise<void> {
      await this.save({ ...get(store), ...update });
    }
  };
}

export const preferences = createPreferencesStore();
