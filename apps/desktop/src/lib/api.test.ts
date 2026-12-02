import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiClient, normalizeServerUrl } from './api';
import { PROTOCOL_VERSION, SANSER_VERSION, type DeviceRegistration } from './types';

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe('normalizeServerUrl', () => {
  it('keeps enhanced voice admission account-authenticated, uncached and on the selected server', async () => {
    const fetchMock=vi.fn<typeof fetch>()
      .mockResolvedValueOnce(new Response(JSON.stringify({gateway:true})))
      .mockResolvedValueOnce(new Response(JSON.stringify({provider:'livekit-lab',url:'wss://voice.example/',token:'abc.def.ghi'})));
    vi.stubGlobal('fetch',fetchMock);
    const client=new ApiClient('https://chosen.example',()=>Promise.resolve('account-token'));
    expect(await client.voiceGatewayAvailable()).toBe(true);
    expect(await client.voiceGatewayCredentials('group','device')).toEqual({url:'wss://voice.example/',token:'abc.def.ghi'});
    expect(fetchMock.mock.calls[1]?.[0]).toBe('https://chosen.example/api/v2/sharing/group/voice-lab/credentials');
    expect(fetchMock.mock.calls[1]?.[1]).toMatchObject({cache:'no-store',redirect:'error',credentials:'omit',headers:{Authorization:'Bearer account-token'}});
  });
  it.each(['login', 'register'] as const)('sends actual device labels and a stable installation ID on %s', async (action) => {
    const fetchMock = vi.fn<typeof fetch>().mockImplementation(() => Promise.resolve(new Response('{}')));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve(null));
    const device = { installationId: '11111111-1111-4111-8111-111111111111', deviceName: 'Office Mac', platform: 'macos-aarch64' };
    if (action === 'login') await client.login('test@example.test', 'private-password', device);
    else await client.register('test@example.test', 'private-password', '', device);
    const body = fetchMock.mock.calls[0]?.[1]?.body;
    expect(JSON.parse(typeof body === 'string' ? body : '{}')).toMatchObject(device);
  });

  it('supports an older server without changing the chosen endpoint or losing device labels', async () => {
    const fetchMock = vi.fn<typeof fetch>()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: { code: 'validation', message: 'invalid JSON payload: unknown field `installationId`' } }), { status: 422 }))
      .mockResolvedValueOnce(new Response('{}'));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://chosen.example', () => Promise.resolve(null));
    await client.login('test@example.test', 'private-password', { installationId: 'stable-id', deviceName: 'Office PC', platform: 'windows-x86_64' });
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual(['https://chosen.example/api/v2/auth/login', 'https://chosen.example/api/v2/auth/login']);
    const body = fetchMock.mock.calls[1]?.[1]?.body;
    expect(JSON.parse(typeof body === 'string' ? body : '{}')).toEqual({ email: 'test@example.test', password: 'private-password', deviceName: 'Office PC', platform: 'windows-x86_64' });
  });

  it('never retries an invalid password or unrelated validation error', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify({ error: { message: 'authentication is required' } }), { status: 401 }));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve(null));
    await expect(client.login('test@example.test', 'bad-password', { installationId: 'stable-id', deviceName: 'PC', platform: 'windows' })).rejects.toThrow();
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });
  it('keeps invitation consent separate from creating a media session', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockImplementation(() => Promise.resolve(new Response(JSON.stringify({
      id: 'group', state: 'preparing', members: []
    }), { status: 200, headers: { 'content-type': 'application/json' } })));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('token'));
    await client.createSharingGroup('host');
    await client.inviteViewer('group', 'viewer');
    const agreed = await client.respondSharingInvitation('group', 'member', 'viewer', true);
    expect(agreed.state).toBe('preparing');
    expect(fetchMock.mock.calls.every(([url]) => typeof url === 'string' && url.includes('/api/v2/sharing'))).toBe(true);
    const request = fetchMock.mock.calls[2]?.[1];
    expect(JSON.parse(typeof request?.body === 'string' ? request.body : '{}')).toEqual({ viewerDeviceId: 'viewer', accept: true });
  });
  it('preserves the server-issued view-only permission', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify({
      id: 'session-id', hostDeviceId: 'host-id', requesterDeviceId: 'viewer-id',
      state: 'pending', accessMode: 'view-only'
    }), { status: 200, headers: { 'content-type': 'application/json' } }));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('token'));
    const created = await client.createSession('host-id', 'viewer-id', 'auto', 'balanced', 'h264', 'view-only');
    expect(created.accessMode).toBe('view-only');
    const init = fetchMock.mock.calls[0]?.[1];
    expect(JSON.parse(typeof init?.body === 'string' ? init.body : '{}')).toHaveProperty('accessMode', 'view-only');
  });
  it('allows HTTPS and loopback HTTP', () => {
    expect(normalizeServerUrl('https://sanser.example/')).toBe('https://sanser.example');
    expect(normalizeServerUrl('http://127.0.0.1:5174')).toBe('http://127.0.0.1:5174');
  });

  it('rejects insecure remote and credential-bearing URLs', () => {
    expect(() => normalizeServerUrl('http://example.test')).toThrow();
    expect(() => normalizeServerUrl('https://user:password@example.test')).toThrow();
  });

  it('uses the v2 requester and heartbeat contracts', async () => {
    const fetchMock = vi
      .fn<typeof fetch>()
      .mockResolvedValueOnce(new Response(null, { status: 204 }))
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            id: 'session-id',
            hostDeviceId: 'host-id',
            state: 'pending',
            networkMode: 'auto',
            qualityProfile: 'balanced',
            createdAt: 1_700_000_000,
            updatedAt: 1_700_000_000
          }),
          { status: 200, headers: { 'content-type': 'application/json' } }
        )
      );
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('access-token'));

    await client.heartbeatDevice('requester-id', false);
    await client.createSession('host-id', 'requester-id', 'auto', 'balanced', 'hevc');

    const heartbeatInit = fetchMock.mock.calls[0]?.[1];
    const sessionInit = fetchMock.mock.calls[1]?.[1];
    const heartbeatBody = typeof heartbeatInit?.body === 'string' ? heartbeatInit.body : '';
    const sessionBody = typeof sessionInit?.body === 'string' ? sessionInit.body : '';
    expect(JSON.parse(heartbeatBody)).toEqual({ deviceId: 'requester-id', streaming: false });
    expect(JSON.parse(sessionBody)).toEqual({
      hostDeviceId: 'host-id',
      requesterDeviceId: 'requester-id',
      networkMode: 'auto',
      qualityProfile: 'balanced',
      requestedCodec: 'hevc'
    });
  });

  it('sends Custom stream values with a session request and reads them back', async () => {
    const session = { id: 's1', requesterDeviceId: 'r', hostDeviceId: 'h', state: 'pending', networkMode: 'auto', qualityProfile: 'custom', requestedCodec: 'auto',
      requestedStream: { resolution: '1440p', fps: 60, bitrateMbps: 30 }, createdAt: 1_700_000_000, updatedAt: 1_700_000_000 };
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(session), { status: 200, headers: { 'content-type': 'application/json' } }));
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('access-token'));
    const created = await client.createSession('h', 'r', 'auto', 'custom', 'auto', 'control', { resolution: '1440p', fps: 60, bitrateMbps: 30 });
    const init = fetchMock.mock.calls[0]?.[1];
    const body = JSON.parse(typeof init?.body === 'string' ? init.body : '{}') as Record<string, unknown>;
    expect(body.requestedStream).toEqual({ resolution: '1440p', fps: 60, bitrateMbps: 30 });
    expect(created.requestedStream).toEqual({ resolution: '1440p', fps: 60, bitrateMbps: 30 });
    await client.createSession('h', 'r', 'auto', 'balanced', 'auto', 'control', { resolution: '1440p', fps: 60, bitrateMbps: 30 });
    const preset = fetchMock.mock.calls[1]?.[1];
    expect(JSON.parse(typeof preset?.body === 'string' ? preset.body : '{}')).not.toHaveProperty('requestedStream');
  });

  it('marks a device offline through the dedicated presence endpoint', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValue(
      new Response(
        JSON.stringify({
          id: 'device-id',
          name: 'This Mac',
          platform: 'macos-arm64',
          online: false,
          streaming: false,
          sanserVersion: '2.0.0',
          codecs: ['h264', 'hevc'],
          nativeTransport: true,
          webrtc: false,
          audio: true,
          gamepad: false
        }),
        { status: 200, headers: { 'content-type': 'application/json' } }
      )
    );
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('access-token'));

    const device = await client.offlineDevice('device-id');

    const [url, init] = fetchMock.mock.calls[0] ?? [];
    const body = typeof init?.body === 'string' ? init.body : '';
    expect(url).toBe('https://sanser.example/api/v2/devices/offline');
    expect(init?.method).toBe('POST');
    expect(JSON.parse(body)).toEqual({ deviceId: 'device-id' });
    expect(device.online).toBe(false);
  });

  it('keeps native session credentials in memory without logging the token', async () => {
    const nativeToken = 'snv2_ephemeral_token_that_must_not_be_logged';
    const logSpy = vi.spyOn(console, 'log').mockImplementation(() => undefined);
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValue(
      new Response(
        JSON.stringify({
          sessionId: 'session/id',
          deviceId: 'device id',
          peerDeviceId: 'peer-id',
          peerRouteAddress: '192.0.2.10',
          basePort: 49_000,
          expiresAt: 1_900_000_000,
          sessionToken: nativeToken
        }),
        { status: 200, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } }
      )
    );
    vi.stubGlobal('fetch', fetchMock);
    const client = new ApiClient('https://sanser.example', () => Promise.resolve('access-token'));

    const credentials = await client.sessionCredentials('session/id', 'device id');

    const [url, init] = fetchMock.mock.calls[0] ?? [];
    expect(url).toBe('https://sanser.example/api/v2/sessions/session%2Fid/credentials?deviceId=device%20id');
    expect(init?.method ?? 'GET').toBe('GET');
    expect(init?.body).toBeUndefined();
    expect(credentials.sessionToken).toBe(nativeToken);
    expect(logSpy).not.toHaveBeenCalled();
    expect(warnSpy).not.toHaveBeenCalled();
    expect(errorSpy).not.toHaveBeenCalled();
  });
});


describe('device registration compatibility', () => {
  const registration: DeviceRegistration = {
    id: 'stable-client-id', name: 'This Mac', platform: 'macos-aarch64',
    osVersion: 'macos-aarch64', gpu: 'Not reported', version: SANSER_VERSION,
    protocolVersion: PROTOCOL_VERSION, deviceRole: 'client', crossPlatform: true,
    codecs: ['h264', 'hevc'], nativeTransport: true, webRtc: false,
    audio: true, gamepad: false, routeAddress: '192.0.2.10'
  };
  const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
    status, headers: { 'content-type': 'application/json' }
  });
  const schemaError = (field: string) => json({ error: {
    code: 'invalid_json', message: `invalid JSON payload: unknown field \`${field}\`, expected one of id, name, platform`
  } }, 422);
  const client = () => new ApiClient('https://sanser.example', () => Promise.resolve('access-token'));

  it('preserves explicit roles and capabilities on an updated server', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(json(registration));
    vi.stubGlobal('fetch', fetchMock);
    const device = await client().registerDevice(registration);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(fetchMock.mock.calls[0]?.[1]?.body).toBe(JSON.stringify(registration));
    expect(device.deviceRole).toBe('client');
    expect(device.crossPlatform).toBe(true);
  });

  it('keeps the stable role ID when an older server does not yet support computer grouping', async () => {
    const current = { ...registration, computerId: 'saved-computer-id' };
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(schemaError('computerId'))
      .mockResolvedValueOnce(json(registration));
    vi.stubGlobal('fetch', fetchMock);
    const device = await client().registerDevice(current);
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(fetchMock.mock.calls[1]?.[1]?.body).toBe(JSON.stringify(registration));
    expect(device.id).toBe(registration.id);
  });

  it.each(['deviceRole', 'crossPlatform'])('retries a rejected %s field with the same identity and legacy fields', async (field) => {
    const fetchMock = vi.fn<typeof fetch>()
      .mockResolvedValueOnce(schemaError(field))
      .mockResolvedValueOnce(json({ id: registration.id, platform: registration.platform, online: true }));
    vi.stubGlobal('fetch', fetchMock);
    const device = await client().registerDevice(registration);
    expect(fetchMock).toHaveBeenCalledTimes(2);
    const body = fetchMock.mock.calls[1]?.[1]?.body;
    const expected: Partial<DeviceRegistration> = { ...registration };
    delete expected.deviceRole;
    delete expected.crossPlatform;
    expect(body).toBe(JSON.stringify(expected));
    expect(registration.deviceRole).toBe('client');
    expect(device.online).toBe(true);
    expect(device.crossPlatform).toBe(false);
  });

  it('allows legacy Windows host registration', async () => {
    const host = { ...registration, deviceRole: 'host' as const, platform: 'windows-x86_64' };
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(schemaError('deviceRole'))
      .mockResolvedValueOnce(json({ id: host.id, platform: host.platform }));
    vi.stubGlobal('fetch', fetchMock);
    await client().registerDevice(host);
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it.each([
    { deviceRole: 'host' as const, platform: 'macos-aarch64' },
    { deviceRole: 'client' as const, platform: 'windows-x86_64' }
  ])('requires a server update for $platform $deviceRole', async (role) => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(schemaError('deviceRole'));
    vi.stubGlobal('fetch', fetchMock);
    await expect(client().registerDevice({ ...registration, ...role }))
      .rejects.toMatchObject({ code: 'server_upgrade_required' });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it.each([
    [401, 'Unauthenticated'], [500, 'Internal error'], [422, 'unknown field `unrelated`']
  ])('does not retry unrelated registration failures (%s)', async (status, message) => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(json({ error: { message } }, status));
    vi.stubGlobal('fetch', fetchMock);
    await expect(client().registerDevice(registration)).rejects.toMatchObject({ status });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('does not retry a network failure', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockRejectedValueOnce(new TypeError('Failed to fetch'));
    vi.stubGlobal('fetch', fetchMock);
    await expect(client().registerDevice(registration)).rejects.toMatchObject({ code: 'network_error' });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('reports a failed fallback without retrying indefinitely', async () => {
    const fetchMock = vi.fn<typeof fetch>().mockResolvedValueOnce(schemaError('deviceRole'))
      .mockResolvedValueOnce(json({ error: { message: 'Service unavailable' } }, 503));
    vi.stubGlobal('fetch', fetchMock);
    await expect(client().registerDevice(registration)).rejects.toMatchObject({ status: 503 });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });
});
