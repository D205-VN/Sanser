import type {
  Account,
  AuthResult,
  ConnectionSession,
  RequestedStream,
  SharedRegion,
  CreatedGuestGrant,
  FriendComputer,
  IncomingFriendSharing,
  SharingFriendInvite,
  FriendsOverview,
  Friend,
  GuestDeviceInfo,
  GuestGrant,
  GuestRedemption,
  Device,
  DeviceRegistration,
  HistoryEntry,
  HistoryQuery,
  IceConfiguration,
  LoginSession,
  NativeSessionCredentials,
  NetworkMode,
  QualityProfile,
  RecordingConsent,
  RecordingConsentAction,
  SharingGroup,
  WakeInterface
} from './types';
import { normalizeSharedRegion } from './friends';
import type { LoginDevice } from './platform';
import type { ExamApp, ExamHeartbeat, ExamPolicy, ExamRoom, ExamRoomDetail, ExamScreen, ExamScreenPace } from './exam';
import type { HostMeasurement, StreamAdvice, StreamAdviceRequest } from './streamAdvisor';
import type { SessionQuality } from './sessionQuality';
import type { SessionStreamChange } from './streamProfile';

export class ApiError extends Error {
  constructor(
    message: string,
    readonly status: number,
    readonly code: string,
    readonly requestId: string | null,
    /** Set with code `email_verification_required`: enter the emailed code. */
    readonly challenge: { token: string; expiresAt: number; emailHint: string } | null = null
  ) {
    super(message);
    this.name = 'ApiError';
  }
}

export function normalizeServerUrl(raw: string): string {
  const input = raw.trim();
  if (!input) throw new Error('Server URL is required');

  let url: URL;
  try {
    url = new URL(input);
  } catch {
    throw new Error('Server URL is invalid');
  }

  const loopback = url.hostname === 'localhost' || url.hostname === '127.0.0.1' || url.hostname === '[::1]';
  if (url.protocol !== 'https:' && !(url.protocol === 'http:' && loopback)) {
    throw new Error('Use HTTPS, or HTTP only for a local server');
  }
  if (url.username || url.password || url.search || url.hash) {
    throw new Error('Server URL cannot include credentials, query parameters, or a fragment');
  }
  url.pathname = url.pathname.replace(/\/+$/, '');
  return url.toString().replace(/\/$/, '');
}

interface ErrorEnvelope {
  error?: { code?: string; message?: string; challengeToken?: string; challengeExpiresAt?: number; emailHint?: string };
  message?: string;
  code?: string;
}

interface PageEnvelope<T> {
  items: T[];
  nextCursor?: string | null;
}

interface RawLoginSession extends Omit<LoginSession, 'createdAt' | 'lastSeenAt' | 'expiresAt'> {
  createdAt: string | number;
  lastSeenAt: string | number;
  expiresAt: string | number;
}

interface RawDevice extends Omit<Partial<Device>, 'wakeOnLan'> {
  sanserVersion?: string;
  osVersion?: string;
  codecs?: string[];
  nativeTransport?: boolean;
  webRtc?: boolean;
  webrtc?: boolean;
  audio?: boolean;
  gamepad?: boolean;
  routeAddress?: string | null;
  wakeOnLan?: { interfaces?: WakeInterface[] } | WakeInterface[];
}

interface RawHistoryEntry extends Omit<Partial<HistoryEntry>, 'startedAt' | 'connectedAt' | 'endedAt' | 'route' | 'quality'> {
  quality?: Record<string, unknown> | null;
  startedAt?: number | string;
  connectedAt?: number | string | null;
  endedAt?: number | string | null;
  route?: string | null;
}

function wakeInterfaces(raw: RawDevice['wakeOnLan']): WakeInterface[] | undefined {
  const items = Array.isArray(raw) ? raw : raw?.interfaces;
  const valid = (items ?? []).filter((item: Partial<WakeInterface> | null): item is WakeInterface =>
    typeof item?.macAddress === 'string' && typeof item.ipv4Address === 'string' &&
    typeof item.prefixLength === 'number' && typeof item.broadcastAddress === 'string');
  return valid.length > 0 ? valid : undefined;
}

/** Keeps only finite, non-negative numbers; no seconds means no report. */
export function normalizeSessionQuality(raw: RawHistoryEntry['quality']): SessionQuality | undefined {
  if (!raw || typeof raw.seconds !== 'number' || !Number.isFinite(raw.seconds) || raw.seconds <= 0) return undefined;
  const quality: SessionQuality = { seconds: Math.round(raw.seconds) };
  for (const key of ['rttMs', 'fps', 'deliveredMbps', 'budgetMbps', 'ceilingMbps'] as const) {
    const value = raw[key];
    if (typeof value === 'number' && Number.isFinite(value) && value >= 0) quality[key] = value;
  }
  return quality;
}

export function normalizeHistoryEntry(raw: RawHistoryEntry): HistoryEntry {
  const state = raw.state;
  return {
    id: raw.id ?? '',
    requesterDeviceId: raw.requesterDeviceId ?? '',
    requesterName: raw.requesterName ?? 'Unnamed computer',
    requesterPlatform: raw.requesterPlatform ?? '',
    requesterComputerId: raw.requesterComputerId,
    hostDeviceId: raw.hostDeviceId ?? '',
    hostName: raw.hostName ?? 'Unnamed computer',
    hostPlatform: raw.hostPlatform ?? '',
    hostComputerId: raw.hostComputerId,
    state: state === 'pending' || state === 'accepted' || state === 'rejected' || state === 'expired' ? state : 'disconnected',
    accessMode: raw.accessMode === 'view-only' ? 'view-only' : 'control',
    route: raw.route === 'direct' || raw.route === 'relay' ? raw.route : null,
    sharedView: raw.sharedView === true,
    startedAt: dateString(raw.startedAt) ?? new Date(0).toISOString(),
    connectedAt: dateString(raw.connectedAt),
    endedAt: dateString(raw.endedAt),
    durationSeconds: typeof raw.durationSeconds === 'number' ? raw.durationSeconds : null,
    endReason: raw.endReason ?? null,
    ...(normalizeSessionQuality(raw.quality) ? { quality: normalizeSessionQuality(raw.quality) } : {})
  };
}

interface RawSession extends Omit<Partial<ConnectionSession>, 'createdAt' | 'updatedAt' | 'guest' | 'requestedStream' | 'sharedRegion'> {
  requestedStream?: { resolution?: unknown; fps?: unknown; bitrateMbps?: unknown } | null;
  sharedRegion?: Partial<SharedRegion> | null;
  state?: ConnectionSession['status'];
  selectedTransport?: string | null;
  createdAt?: string | number;
  updatedAt?: string | number;
  mediaCredential?: string;
  guest?: { name?: unknown; friend?: unknown } | null;
}

const STREAM_RESOLUTIONS = ['auto', '720p', '1080p', '1440p', '2160p'] as const;

/** Server values are checked again: an unknown size or rate is ignored. */
export function normalizeRequestedStream(raw: RawSession['requestedStream']): RequestedStream | undefined {
  if (!raw) return undefined;
  const resolution = STREAM_RESOLUTIONS.find((value) => value === raw.resolution);
  const { fps, bitrateMbps } = raw;
  if (!resolution || typeof fps !== 'number' || typeof bitrateMbps !== 'number') return undefined;
  if (!Number.isFinite(fps) || fps < 30 || fps > 120 || !Number.isFinite(bitrateMbps) || bitrateMbps < 1 || bitrateMbps > 200) return undefined;
  // The encoder runs at 30, 60, 90 or 120 FPS: take the nearest one below.
  const rate: RequestedStream['fps'] = fps >= 120 ? 120 : fps >= 90 ? 90 : fps >= 60 ? 60 : 30;
  return { resolution, fps: rate, bitrateMbps: Math.round(bitrateMbps) };
}

function dateString(value: string | number | null | undefined): string | null {
  if (value === null || value === undefined) return null;
  if (typeof value === 'number') return new Date(value < 10_000_000_000 ? value * 1_000 : value).toISOString();
  return value;
}

function normalizeDevice(raw: RawDevice): Device {
  const codecs = (raw.capabilities?.codecs ?? raw.codecs ?? ['auto'])
    .filter((item): item is 'auto' | 'h264' | 'hevc' => item === 'auto' || item === 'h264' || item === 'hevc');
  return {
    id: raw.id ?? '',
    computerId: raw.computerId,
    name: raw.name ?? 'Unnamed computer',
    deviceRole: raw.deviceRole,
    crossPlatform: raw.crossPlatform === true,
    platform: raw.platform ?? raw.osVersion ?? 'Unknown',
    gpu: raw.gpu || null,
    online: raw.online === true,
    streaming: raw.streaming === true,
    version: raw.version ?? raw.sanserVersion ?? 'Unknown',
    latencyMs: typeof raw.latencyMs === 'number' ? raw.latencyMs : null,
    networkQuality: raw.networkQuality ?? 'unknown',
    route: raw.route ?? raw.routeAddress ?? null,
    capabilities: {
      codecs: codecs.length > 0 ? codecs : ['auto'],
      nativeTransport: raw.capabilities?.nativeTransport ?? raw.nativeTransport === true,
      webRtc: raw.capabilities?.webRtc ?? (raw.webRtc === true || raw.webrtc === true),
      audio: raw.capabilities?.audio ?? raw.audio === true,
      gamepad: raw.capabilities?.gamepad ?? raw.gamepad === true
    },
    lastSeenAt: dateString(raw.lastSeenAt),
    pinned: raw.pinned === true,
    wakeOnLan: wakeInterfaces(raw.wakeOnLan)
  };
}

function normalizeConnectionSession(raw: RawSession): ConnectionSession {
  const selected = raw.transport ?? raw.selectedTransport;
  return {
    id: raw.id ?? '',
    requesterDeviceId: raw.requesterDeviceId ?? '',
    accessMode: raw.accessMode === 'view-only' ? 'view-only' : 'control',
    hostDeviceId: raw.hostDeviceId ?? '',
    sharingId: raw.sharingId,
    status: raw.status ?? raw.state ?? 'pending',
    transport: selected === 'native' || selected === 'webrtc' ? selected : null,
    networkMode: raw.networkMode ?? 'auto',
    qualityProfile: raw.qualityProfile ?? 'auto',
    requestedCodec:
      raw.requestedCodec === 'h264' || raw.requestedCodec === 'hevc' ? raw.requestedCodec : 'auto',
    ...(raw.ultraLowLatency === true ? { ultraLowLatency: true } : {}),
    createdAt: dateString(raw.createdAt) ?? new Date().toISOString(),
    updatedAt: dateString(raw.updatedAt) ?? undefined,
    requesterReadyAt: dateString(raw.requesterReadyAt) ?? undefined,
    address: raw.address,
    port: raw.port,
    sessionToken: raw.sessionToken ?? raw.mediaCredential,
    ...(raw.guest && typeof raw.guest.name === 'string' ? { guest: { name: raw.guest.name, ...(raw.guest.friend === true ? { friend: true } : {}) } } : {}),
    ...(normalizeRequestedStream(raw.requestedStream) ? { requestedStream: normalizeRequestedStream(raw.requestedStream) } : {}),
    ...(normalizeSharedRegion(raw.sharedRegion) ? { sharedRegion: normalizeSharedRegion(raw.sharedRegion) ?? undefined } : {})
  };
}

type TokenProvider = () => Promise<string | null>;

export class ApiClient {
  private readonly baseUrl: string;

  constructor(
    serverUrl: string,
    private readonly tokenProvider: TokenProvider = () => Promise.resolve(null),
    private readonly timeoutMs = 12_000,
    private readonly renewAuthentication?: () => Promise<boolean>,
    private readonly authenticatedActivity?: () => Promise<void>
  ) {
    this.baseUrl = normalizeServerUrl(serverUrl);
  }

  get serverUrl(): string {
    return this.baseUrl;
  }

  async getAccessToken(): Promise<string | null> {
    return this.tokenProvider();
  }

  async voiceGatewayAvailable(): Promise<boolean> {
    const result = await this.request<{ gateway?: boolean }>('/api/v2/voice-lab/capabilities');
    return result.gateway === true;
  }

  async voiceGatewayCredentials(sharingId: string, deviceId: string): Promise<{ url: string; token: string }> {
    const result = await this.request<{ provider: string; url: string; token: string }>(`/api/v2/sharing/${encodeURIComponent(sharingId)}/voice-lab/credentials`, {
      method: 'POST', body: { deviceId }
    });
    if (result.provider !== 'livekit-lab' || typeof result.url !== 'string' || typeof result.token !== 'string') throw new Error('Voice server returned an invalid credential');
    return { url: result.url, token: result.token };
  }

  async register(email: string, password: string, displayName?: string, device?: LoginDevice): Promise<AuthResult> {
    return this.authenticate('/api/v2/auth/register', { email, password, displayName: displayName?.trim() || email.split('@')[0]?.slice(0, 80) || 'Sanser user' }, device);
  }

  async login(email: string, password: string, device?: LoginDevice): Promise<AuthResult> {
    return this.authenticate('/api/v2/auth/login', { email, password }, device);
  }

  private async authenticate(path: string, credentials: Record<string, string>, device?: LoginDevice): Promise<AuthResult> {
    const body = { ...credentials, ...device };
    try {
      return await this.request(path, { method: 'POST', body, authenticated: false });
    } catch (error) {
      // Older servers reject the new optional identity field. Retry only that schema
      // incompatibility, keeping the chosen server and the existing device labels.
      if (!device || !(error instanceof ApiError) || ![400, 422].includes(error.status) ||
          !/unknown field [`']installationId[`']/.test(error.message)) throw error;
      const labels = { deviceName: device.deviceName, platform: device.platform };
      return this.request(path, { method: 'POST', body: { ...credentials, ...labels }, authenticated: false });
    }
  }

  async refresh(refreshToken: string): Promise<AuthResult> {
    return this.request('/api/v2/auth/refresh', {
      method: 'POST',
      body: { refreshToken },
      authenticated: false
    });
  }

  async logout(refreshToken: string | null): Promise<void> {
    await this.request('/api/v2/auth/logout', { method: 'POST', body: { refreshToken } });
  }

  async account(): Promise<Account> {
    return this.request('/api/v2/account');
  }

  async changePassword(currentPassword: string, newPassword: string): Promise<void> {
    await this.request('/api/v2/account/password', {
      method: 'POST',
      body: { currentPassword, newPassword }
    });
  }

  async devices(cursor?: string): Promise<PageEnvelope<Device>> {
    const query = cursor ? `?cursor=${encodeURIComponent(cursor)}` : '';
    const response = await this.request<PageEnvelope<RawDevice> | RawDevice[]>(`/api/v2/devices${query}`);
    return Array.isArray(response)
      ? { items: response.map(normalizeDevice) }
      : { ...response, items: response.items.map(normalizeDevice) };
  }

  async renameDevice(id: string, name: string): Promise<Device> {
    const response = await this.request<RawDevice>(`/api/v2/devices/${encodeURIComponent(id)}`, {
      method: 'PATCH',
      body: { name }
    });
    return normalizeDevice(response);
  }

  async pinDevice(id: string, pinned: boolean): Promise<Device> {
    const response = await this.request<RawDevice>(`/api/v2/devices/${encodeURIComponent(id)}`, {
      method: 'PATCH',
      body: { pinned }
    });
    return normalizeDevice(response);
  }

  async removeDevice(id: string): Promise<void> {
    await this.request(`/api/v2/devices/${encodeURIComponent(id)}`, { method: 'DELETE' });
  }

  async registerDevice(device: DeviceRegistration): Promise<Device> {
    try {
      return normalizeDevice(await this.request<RawDevice>('/api/v2/devices/register', { method: 'POST', body: device }));
    } catch (error) {
      // Older servers reject these additions before registering the device. Only
      // retry a confirmed schema rejection; never retry auth or network failures.
      if (device.computerId && error instanceof ApiError && [400, 422].includes(error.status) &&
          /unknown field [`'"]computerId[`'"]/.test(error.message)) {
        const compatible = { ...device };
        delete compatible.computerId;
        return this.registerDevice(compatible);
      }
      if (!(error instanceof ApiError) || ![400, 422].includes(error.status) ||
          !/unknown field [`'"](?:deviceRole|crossPlatform)[`'"]/.test(error.message)) throw error;

      const platform = device.platform.toLowerCase();
      const legacyRole = (device.deviceRole === 'client' && platform.startsWith('mac')) ||
        (device.deviceRole === 'host' && platform.startsWith('windows'));
      if (!legacyRole) {
        throw new ApiError(
          'This server needs an update to support Mac hosting and Windows clients. Update the Sanser server before enabling this role.',
          error.status, 'server_upgrade_required', error.requestId
        );
      }
      const legacyDevice: Partial<DeviceRegistration> = { ...device };
      delete legacyDevice.deviceRole;
      delete legacyDevice.crossPlatform;
      delete legacyDevice.computerId;
      return normalizeDevice(await this.request<RawDevice>('/api/v2/devices/register', { method: 'POST', body: legacyDevice }));
    }
  }

  /** Shares this host's wakeable adapters. Requires a server with Wake-on-LAN support. */
  async setWakeOnLan(id: string, interfaces: WakeInterface[]): Promise<Device> {
    return normalizeDevice(await this.request<RawDevice>(`/api/v2/devices/${encodeURIComponent(id)}/wake-on-lan`, {
      method: 'PUT',
      body: { interfaces }
    }));
  }

  async clearWakeOnLan(id: string): Promise<void> {
    await this.request(`/api/v2/devices/${encodeURIComponent(id)}/wake-on-lan`, { method: 'DELETE' });
  }

  async connectionHistory(query: HistoryQuery = {}): Promise<PageEnvelope<HistoryEntry>> {
    const params = new URLSearchParams();
    if (query.cursor) params.set('cursor', query.cursor);
    if (query.limit) params.set('limit', String(query.limit));
    if (query.deviceIds?.length) params.set('deviceIds', query.deviceIds.join(','));
    if (query.direction && query.direction !== 'any') params.set('direction', query.direction);
    const search = params.toString();
    const response = await this.request<PageEnvelope<RawHistoryEntry>>(`/api/v2/account/history${search ? `?${search}` : ''}`);
    return { items: response.items.map(normalizeHistoryEntry), nextCursor: response.nextCursor ?? null };
  }

  async heartbeatDevice(id: string, streaming: boolean, routeAddress?: string): Promise<void> {
    await this.request('/api/v2/devices/heartbeat', {
      method: 'POST',
      body: { deviceId: id, streaming, routeAddress }
    });
  }

  async offlineDevice(id: string): Promise<Device> {
    return normalizeDevice(
      await this.request<RawDevice>('/api/v2/devices/offline', {
        method: 'POST',
        body: { deviceId: id }
      })
    );
  }

  async createSession(
    hostDeviceId: string,
    requesterDeviceId: string,
    networkMode: NetworkMode,
    qualityProfile: QualityProfile,
    requestedCodec: 'auto' | 'h264' | 'hevc',
    accessMode: 'control' | 'view-only' = 'control',
    requestedStream?: RequestedStream,
    ultraLowLatency = false
  ): Promise<ConnectionSession> {
    const response = await this.request<RawSession>('/api/v2/sessions', {
      method: 'POST',
      body: { hostDeviceId, requesterDeviceId, networkMode, qualityProfile, requestedCodec,
        ...(accessMode === 'view-only' ? { accessMode } : {}),
        ...(ultraLowLatency ? { ultraLowLatency } : {}),
        // Only Custom carries values; the server ignores them otherwise.
        ...(qualityProfile === 'custom' && requestedStream ? { requestedStream } : {}) }
    });
    return normalizeConnectionSession(response);
  }

  /** The viewer changes quality while connected; the host uses it after the next reconnect. */
  async updateSessionStream(id: string, deviceId: string, change: SessionStreamChange): Promise<ConnectionSession> {
    const response = await this.request<RawSession>(`/api/v2/sessions/${encodeURIComponent(id)}/stream`, {
      method: 'POST',
      body: { deviceId, ...change }
    });
    return normalizeConnectionSession(response);
  }

  /** What this side measured during a session; feeds stream suggestions. */
  async reportSessionQuality(id: string, body: SessionQuality & { deviceId: string }): Promise<void> {
    await this.request(`/api/v2/sessions/${encodeURIComponent(id)}/quality`, { method: 'POST', body });
  }

  async sharingGroups(): Promise<PageEnvelope<SharingGroup>> {
    return this.request('/api/v2/sharing');
  }

  async supportsSharingMedia(): Promise<boolean> {
    const health = await this.request<{ features?: string[] }>('/api/v2/health');
    return health.features?.includes('sharing-media') === true;
  }

  async createSharingGroup(hostDeviceId: string, maxViewers = 3, networkMode: Exclude<NetworkMode, 'manual'> = 'auto', qualityProfile: Exclude<QualityProfile, 'custom'> = 'balanced'): Promise<SharingGroup> {
    return this.request('/api/v2/sharing', { method: 'POST', body: { hostDeviceId, maxViewers, networkMode, qualityProfile } });
  }

  async getSharingGroup(id: string): Promise<SharingGroup> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}`);
  }

  async inviteViewer(id: string, viewerDeviceId: string): Promise<SharingGroup> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/invite`, {
      method: 'POST', body: { viewerDeviceId }
    });
  }

  async respondSharingInvitation(id: string, memberId: string, viewerDeviceId: string, accept: boolean): Promise<SharingGroup> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/members/${encodeURIComponent(memberId)}/respond`, {
      method: 'POST', body: { viewerDeviceId, accept }
    });
  }

  async stopSharingGroup(id: string): Promise<SharingGroup> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/stop`, { method: 'POST' });
  }

  async removeSharingViewer(id: string, memberId: string): Promise<SharingGroup> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/members/${encodeURIComponent(memberId)}/remove`, { method: 'POST' });
  }

  async sharingHeartbeat(id: string, hostDeviceId: string): Promise<void> {
    await this.request(`/api/v2/sharing/${encodeURIComponent(id)}/heartbeat`, { method: 'POST', body: { hostDeviceId } });
  }

  async markSharingStarted(id: string, deviceId: string, requesterReadyAt: string): Promise<void> {
    await this.request(`/api/v2/sessions/${encodeURIComponent(id)}/native-started`, {
      method: 'POST', body: { deviceId, requesterReadyAt: Math.floor(Date.parse(requesterReadyAt) / 1000) }
    });
  }

  async hostSessions(hostDeviceId: string): Promise<PageEnvelope<ConnectionSession>> {
    const response = await this.request<PageEnvelope<RawSession>>(
      `/api/v2/sessions?hostDeviceId=${encodeURIComponent(hostDeviceId)}&state=active`
    );
    return { ...response, items: response.items.map(normalizeConnectionSession) };
  }

  async getSession(id: string): Promise<ConnectionSession> {
    return normalizeConnectionSession(await this.request<RawSession>(`/api/v2/sessions/${encodeURIComponent(id)}`));
  }

  /** `guest` must be passed (after the host saw it is a guest) to accept a guest request. */
  async acceptSession(id: string, guest?: { allowControl: boolean }): Promise<ConnectionSession> {
    return normalizeConnectionSession(
      await this.request<RawSession>(`/api/v2/sessions/${encodeURIComponent(id)}/accept`, {
        method: 'POST',
        ...(guest ? { body: { guestConfirmed: true, accessMode: guest.allowControl ? 'control' : 'view-only' } } : {})
      })
    );
  }

  /** Finishes a sign-in from a new computer, or a sign-up, with the emailed code. */
  async verifyEmailCode(challengeToken: string, code: string): Promise<AuthResult> {
    return this.request('/api/v2/auth/email/verify', {
      method: 'POST', body: { challengeToken, code }, authenticated: false
    });
  }

  /** Emails a password reset code. The answer is the same whether or not the address has an account. */
  async forgotPassword(email: string, device?: LoginDevice): Promise<{ challengeToken: string; challengeExpiresAt: number; emailHint: string }> {
    return this.request('/api/v2/auth/password/forgot', {
      method: 'POST', body: { email, ...device }, authenticated: false
    });
  }

  /** Checks a reset code before the new password is asked for (counts as an attempt). */
  async checkResetCode(challengeToken: string, code: string): Promise<void> {
    await this.request('/api/v2/auth/password/check', {
      method: 'POST', body: { challengeToken, code }, authenticated: false
    });
  }

  /** Sets a new password with the emailed code; every other session is signed out. */
  async resetPassword(challengeToken: string, code: string, newPassword: string): Promise<AuthResult> {
    return this.request('/api/v2/auth/password/reset', {
      method: 'POST', body: { challengeToken, code, newPassword }, authenticated: false
    });
  }

  /** Emails a fresh code; the previous one stops working. */
  async resendEmailCode(challengeToken: string): Promise<{ challengeExpiresAt: number; emailHint: string }> {
    return this.request('/api/v2/auth/email/resend', {
      method: 'POST', body: { challengeToken }, authenticated: false
    });
  }

  async guestGrants(hostDeviceId: string): Promise<GuestGrant[]> {
    return this.request(`/api/v2/guest/grants?hostDeviceId=${encodeURIComponent(hostDeviceId)}`);
  }

  async createGuestGrant(hostDeviceId: string): Promise<CreatedGuestGrant> {
    return this.request('/api/v2/guest/grants', { method: 'POST', body: { hostDeviceId } });
  }

  async revokeGuestGrant(id: string): Promise<void> {
    await this.request(`/api/v2/guest/grants/${encodeURIComponent(id)}/revoke`, { method: 'POST' });
  }

  async redeemGuestCode(accessCode: string, password: string, guestName: string, device: GuestDeviceInfo): Promise<GuestRedemption> {
    const result = await this.request<Omit<GuestRedemption, 'session'> & { session: RawSession }>('/api/v2/guest/redeem', {
      method: 'POST', body: { accessCode, password, guestName, device }, authenticated: false
    });
    return { ...result, session: normalizeConnectionSession(result.session) };
  }

  async friends(): Promise<FriendsOverview> {
    return this.request('/api/v2/friends');
  }

  /** Sends a friend request, or answers theirs if they already asked you. */
  async addFriend(code: string): Promise<Friend> {
    return this.request('/api/v2/friends', { method: 'POST', body: { code } });
  }

  async acceptFriend(id: string): Promise<Friend> {
    return this.request(`/api/v2/friends/${encodeURIComponent(id)}/accept`, { method: 'POST' });
  }

  /** Declines, cancels or ends a friendship; their connections end at once. */
  async removeFriend(id: string): Promise<void> {
    await this.request(`/api/v2/friends/${encodeURIComponent(id)}`, { method: 'DELETE' });
  }

  async newFriendCode(): Promise<FriendsOverview> {
    return this.request('/api/v2/friends/code', { method: 'POST' });
  }

  async friendComputers(id: string): Promise<FriendComputer[]> {
    return this.request(`/api/v2/friends/${encodeURIComponent(id)}/computers`);
  }

  async setFriendAccess(
    id: string,
    hostDeviceId: string,
    shared: boolean,
    allowControl: boolean,
    sharedRegion?: SharedRegion | null
  ): Promise<Friend> {
    const cleanRegion = shared ? normalizeSharedRegion(sharedRegion) : null;
    return this.request(`/api/v2/friends/${encodeURIComponent(id)}/access`, {
      method: 'PUT',
      body: { hostDeviceId, shared, allowControl, ...(cleanRegion ? { sharedRegion: cleanRegion } : {}) }
    });
  }

  /** Asks to connect to a friend's computer. The answer carries a token for that one session. */
  async sharingFriendInvites(id: string): Promise<SharingFriendInvite[]> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/friends`);
  }

  async inviteFriendToSharing(id: string, friendId: string): Promise<SharingFriendInvite[]> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/friends`, { method: 'POST', body: { friendId } });
  }

  async cancelFriendSharingInvite(id: string, inviteId: string): Promise<SharingFriendInvite[]> {
    return this.request(`/api/v2/sharing/${encodeURIComponent(id)}/friends/${encodeURIComponent(inviteId)}/cancel`, { method: 'POST' });
  }

  async incomingFriendSharing(): Promise<IncomingFriendSharing[]> {
    return this.request('/api/v2/friends/sharing-invitations');
  }

  async declineFriendSharing(id: string): Promise<void> {
    await this.request(`/api/v2/friends/sharing-invitations/${encodeURIComponent(id)}/respond`, { method: 'POST', body: { accept: false } });
  }

  /** Joins a friend's sharing group; answers like a friend connection. */
  async joinFriendSharing(id: string, requesterDeviceId: string): Promise<GuestRedemption> {
    const result = await this.request<Omit<GuestRedemption, 'session'> & { session: RawSession }>(`/api/v2/friends/sharing-invitations/${encodeURIComponent(id)}/respond`, {
      method: 'POST', body: { accept: true, requesterDeviceId }
    });
    return { ...result, session: normalizeConnectionSession(result.session) };
  }

  async connectToFriend(hostDeviceId: string, requesterDeviceId: string, networkMode: NetworkMode): Promise<GuestRedemption> {
    const result = await this.request<Omit<GuestRedemption, 'session'> & { session: RawSession }>('/api/v2/friends/connect', {
      method: 'POST', body: { hostDeviceId, requesterDeviceId, networkMode }
    });
    return { ...result, session: normalizeConnectionSession(result.session) };
  }

  async rejectSession(id: string): Promise<void> {
    await this.request(`/api/v2/sessions/${encodeURIComponent(id)}/reject`, { method: 'POST' });
  }

  async sessionCredentials(id: string, deviceId: string): Promise<NativeSessionCredentials> {
    return this.request<NativeSessionCredentials>(
      `/api/v2/sessions/${encodeURIComponent(id)}/credentials?deviceId=${encodeURIComponent(deviceId)}`
    );
  }

  async markNativeReady(id: string, deviceId: string): Promise<ConnectionSession> {
    return normalizeConnectionSession(
      await this.request<RawSession>(`/api/v2/sessions/${encodeURIComponent(id)}/native-ready`, {
        method: 'POST',
        body: { deviceId }
      })
    );
  }

  /** Recording consent relay; no media or file names pass through the server. */
  async recordingConsent(id: string): Promise<RecordingConsent> {
    return this.request<RecordingConsent>(`/api/v2/sessions/${encodeURIComponent(id)}/recording`);
  }

  async updateRecordingConsent(id: string, deviceId: string, action: RecordingConsentAction): Promise<RecordingConsent> {
    return this.request<RecordingConsent>(`/api/v2/sessions/${encodeURIComponent(id)}/recording`, {
      method: 'POST',
      body: { deviceId, action }
    });
  }

  async iceConfiguration(): Promise<IceConfiguration> {
    return this.request<IceConfiguration>('/api/v2/network/ice');
  }

  async disconnectSession(id: string): Promise<void> {
    await this.request(`/api/v2/sessions/${encodeURIComponent(id)}/disconnect`, { method: 'POST' });
  }

  async loginSessions(): Promise<LoginSession[]> {
    const response = await this.request<RawLoginSession[] | PageEnvelope<RawLoginSession>>('/api/v2/account/sessions');
    const items = Array.isArray(response) ? response : response.items;
    return items.map((item) => ({
      ...item,
      createdAt: dateString(item.createdAt) ?? '',
      lastSeenAt: dateString(item.lastSeenAt) ?? '',
      expiresAt: dateString(item.expiresAt) ?? ''
    }));
  }

  async revokeLoginSession(id: string): Promise<void> {
    await this.request(`/api/v2/account/sessions/${encodeURIComponent(id)}`, { method: 'DELETE' });
  }

  async examRooms(): Promise<ExamRoom[]> {
    return this.request<ExamRoom[]>('/api/v2/exams');
  }

  async createExamRoom(
    title: string,
    allowedApps: ExamApp[],
    blockAi: boolean,
    hours: number,
    blockNetwork = false,
    autoPauseAi = true
  ): Promise<ExamRoomDetail> {
    return this.request<ExamRoomDetail>('/api/v2/exams', {
      method: 'POST',
      body: { title, allowedApps, blockAi, autoPauseAi, blockNetwork, hours }
    });
  }

  async examRoom(id: string): Promise<ExamRoomDetail> {
    return this.request<ExamRoomDetail>(`/api/v2/exams/${encodeURIComponent(id)}`);
  }

  async updateExamRoom(
    id: string,
    changes: { allowedApps?: ExamApp[]; blockAi?: boolean; autoPauseAi?: boolean; blockNetwork?: boolean }
  ): Promise<ExamRoomDetail> {
    return this.request<ExamRoomDetail>(`/api/v2/exams/${encodeURIComponent(id)}`, { method: 'PATCH', body: changes });
  }

  async endExamRoom(id: string): Promise<ExamRoomDetail> {
    return this.request<ExamRoomDetail>(`/api/v2/exams/${encodeURIComponent(id)}/end`, { method: 'POST' });
  }

  async examMemberAction(id: string, memberId: string, action: 'pause' | 'resume' | 'remove' | 'watch'): Promise<ExamRoomDetail> {
    return this.request<ExamRoomDetail>(`/api/v2/exams/${encodeURIComponent(id)}/members/${encodeURIComponent(memberId)}/action`, { method: 'POST', body: { action } });
  }

  /** `after` is the newest `seq` already seen (newer servers); `since` is the old Unix-seconds filter. */
  async examScreens(id: string, since: number, after?: number): Promise<ExamScreen[]> {
    const query = after === undefined ? `since=${String(Math.max(0, Math.floor(since)))}` : `after=${String(Math.max(0, Math.floor(after)))}`;
    return this.request<ExamScreen[]>(`/api/v2/exams/${encodeURIComponent(id)}/screens?${query}`);
  }

  /** One screen between heartbeats; 409 until the first heartbeat of this seat. The answer sets the pace. */
  async examScreen(memberId: string, screenshot: string): Promise<ExamScreenPace> {
    return this.request<ExamScreenPace>(`/api/v2/exam-members/${encodeURIComponent(memberId)}/screen`, { method: 'POST', body: { screenshot } });
  }

  async joinExam(code: string, deviceId: string, displayName: string): Promise<ExamPolicy> {
    return this.request<ExamPolicy>('/api/v2/exam-members', { method: 'POST', body: { code, deviceId, displayName } });
  }

  async unlockExam(memberId: string, code: string): Promise<ExamPolicy> {
    return this.request<ExamPolicy>(`/api/v2/exam-members/${encodeURIComponent(memberId)}/unlock`, { method: 'POST', body: { code } });
  }

  async examPolicy(memberId: string): Promise<ExamPolicy> {
    return this.request<ExamPolicy>(`/api/v2/exam-members/${encodeURIComponent(memberId)}`);
  }

  async examHeartbeat(memberId: string, heartbeat: ExamHeartbeat): Promise<ExamPolicy> {
    return this.request<ExamPolicy>(`/api/v2/exam-members/${encodeURIComponent(memberId)}/heartbeat`, { method: 'POST', body: heartbeat });
  }

  async streamAdvisorStatus(): Promise<{ modelAvailable: boolean }> {
    return this.request<{ modelAvailable: boolean }>('/api/v2/advisor/stream');
  }

  async streamAdvice(request: StreamAdviceRequest): Promise<StreamAdvice> {
    return this.request<StreamAdvice>('/api/v2/advisor/stream', { method: 'POST', body: request });
  }

  async createAdvisorProbe(hostDeviceId: string): Promise<{ probeId: string; expiresInSeconds: number; chunkBytes: number }> {
    return this.request('/api/v2/advisor/probes', { method: 'POST', body: { hostDeviceId } });
  }

  async pendingAdvisorProbes(deviceId: string): Promise<{ items: string[] }> {
    return this.request(`/api/v2/advisor/probes?deviceId=${encodeURIComponent(deviceId)}`);
  }

  async advisorProbe(probeId: string): Promise<{ hostAnswered: boolean; host?: HostMeasurement }> {
    return this.request(`/api/v2/advisor/probes/${encodeURIComponent(probeId)}`);
  }

  async finishAdvisorProbe(probeId: string, measurement: HostMeasurement): Promise<void> {
    await this.request(`/api/v2/advisor/probes/${encodeURIComponent(probeId)}/result`, { method: 'POST', body: measurement });
  }

  /** One timed upload chunk; resolves with the bytes sent. */
  async uploadProbeChunk(probeId: string, chunk: Blob): Promise<number> {
    await this.rawTransfer(`/api/v2/advisor/probes/${encodeURIComponent(probeId)}/upload`, 'POST', chunk);
    return chunk.size;
  }

  /** One timed download chunk; resolves with the bytes received. */
  async downloadProbeChunk(probeId: string): Promise<number> {
    const response = await this.rawTransfer(`/api/v2/advisor/probes/${encodeURIComponent(probeId)}/download`, 'GET');
    return (await response.arrayBuffer()).byteLength;
  }

  private async rawTransfer(path: string, method: 'GET' | 'POST', body?: Blob): Promise<Response> {
    const token = await this.tokenProvider();
    let response: Response;
    try {
      response = await fetch(`${this.baseUrl}${path}`, {
        method,
        headers: {
          ...(body ? { 'Content-Type': 'application/octet-stream' } : {}),
          ...(token ? { Authorization: `Bearer ${token}` } : {})
        },
        body,
        cache: 'no-store',
        credentials: 'omit',
        redirect: 'error'
      });
    } catch {
      throw new ApiError('Unable to reach the server', 0, 'network_error', null);
    }
    if (!response.ok) throw new ApiError(`Request failed (${String(response.status)})`, response.status, 'request_failed', response.headers.get('x-request-id'));
    return response;
  }

  private async request<T = unknown>(
    path: string,
    options: {
      method?: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
      body?: unknown;
      authenticated?: boolean;
    } = {},
    retried = false
  ): Promise<T> {
    const requestId = crypto.randomUUID();
    const token = options.authenticated === false ? null : await this.tokenProvider();
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), this.timeoutMs);

    try {
      const response = await fetch(`${this.baseUrl}${path}`, {
        method: options.method ?? 'GET',
        headers: {
          Accept: 'application/json',
          'Content-Type': 'application/json',
          'X-Request-ID': requestId,
          ...(token ? { Authorization: `Bearer ${token}` } : {})
        },
        body: options.body === undefined ? undefined : JSON.stringify(options.body),
        signal: controller.signal,
        cache: 'no-store',
        credentials: 'omit',
        redirect: 'error'
      });

      if (response.status === 401 && options.authenticated !== false && !retried && this.renewAuthentication) {
        window.clearTimeout(timeout);
        if (await this.renewAuthentication()) return await this.request<T>(path, options, true);
      }
      const responseRequestId = response.headers.get('x-request-id');
      if (response.ok && token && options.authenticated !== false) await this.authenticatedActivity?.();
      if (response.status === 204) return undefined as T;

      const payload = (await response.json().catch(() => ({}))) as ErrorEnvelope & { data?: T };
      if (!response.ok) {
        const error = payload.error;
        throw new ApiError(
          error?.message ?? payload.message ?? `Request failed (${String(response.status)})`,
          response.status,
          error?.code ?? payload.code ?? 'request_failed',
          responseRequestId,
          typeof error?.challengeToken === 'string'
            ? { token: error.challengeToken, expiresAt: error.challengeExpiresAt ?? 0, emailHint: error.emailHint ?? '' }
            : null
        );
      }
      return (payload.data === undefined ? payload : payload.data) as T;
    } catch (error) {
      if (error instanceof ApiError) throw error;
      if (error instanceof DOMException && error.name === 'AbortError') {
        throw new ApiError('The server did not respond in time', 0, 'timeout', requestId);
      }
      throw new ApiError('Unable to reach the server', 0, 'network_error', requestId);
    } finally {
      window.clearTimeout(timeout);
    }
  }
}
