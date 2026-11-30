import { get, writable } from 'svelte/store';
import { ApiClient, ApiError } from '../lib/api';
import { loginDevice, secureDelete, secureGet, secureSet } from '../lib/platform';
import type { Account, AuthResult, GuestRedemption } from '../lib/types';
import { diagnostics } from './diagnostics';

export const SESSION_IDLE_MS = 7 * 24 * 60 * 60 * 1_000;
const ACTIVITY_WRITE_INTERVAL_MS = 60_000;
const CLOCK_SKEW_MS = 5 * 60_000;
/** `guest`: a support session joined with a host's code, without an account. */
export type SessionMode = 'signedOut' | 'cloud' | 'guest';
/** `reset`: forgot password; the code comes with a new password. */
export type EmailCodePurpose = 'login' | 'register' | 'reset';

export interface SessionState {
  ready: boolean;
  busy: boolean;
  mode: SessionMode;
  account: Account | null;
  serverUrl: string;
  error: string | null;
  /** Set after a correct password on a new computer, or a sign-up: a code
   *  was emailed to `emailHint` (masked) and must be entered. */
  emailCode: { expiresAt: number; emailHint: string; purpose: EmailCodePurpose } | null;
  /** `friend`: joined a friend's computer while signed in; leaving returns to the account. */
  guest: { hostName: string; deviceId: string; friend?: boolean } | null;
}

interface SavedAuth {
  version: 1;
  serverUrl: string;
  accessToken: string;
  refreshToken: string;
  lastActiveAt: number;
}

let accessToken: string | null = null;
let refreshToken: string | null = null;
let api: ApiClient | null = null;
let savedAuth: SavedAuth | null = null;
let rememberSignIn = false;
let credentialSaved = false;
let lastActivityWrite = 0;
const initial: SessionState = { ready: false, busy: false, mode: 'signedOut', account: null, serverUrl: '', error: null, emailCode: null, guest: null };
/** The pending email-code step; the challenge token lives only in memory. */
let pendingChallenge: { serverUrl: string; token: string; remember: boolean; purpose: EmailCodePurpose } | null = null;

class EmailCodeChallenge extends Error {
  constructor(readonly token: string, readonly expiresAt: number, readonly emailHint: string) { super('An email code is required'); }
}

/** Turns the server's "check your email" answer into the code step. */
function emailChallenge(error: unknown): unknown {
  if (error instanceof ApiError && error.code === 'email_verification_required' && error.challenge) {
    return new EmailCodeChallenge(error.challenge.token, error.challenge.expiresAt, error.challenge.emailHint);
  }
  return error;
}
/** The signed-in account, kept aside while this computer is on a friend's. */
let suspended: {
  api: ApiClient; accessToken: string | null; refreshToken: string | null; savedAuth: SavedAuth | null;
  rememberSignIn: boolean; credentialSaved: boolean; state: SessionState;
} | null = null;
let authWrites = Promise.resolve();
let authGeneration = 0;

function isExpired(lastActiveAt: number): boolean {
  const now = Date.now();
  return now - lastActiveAt >= SESSION_IDLE_MS || lastActiveAt > now + CLOCK_SKEW_MS;
}

function currentAuthExpired(): boolean {
  return savedAuth === null || isExpired(savedAuth.lastActiveAt);
}

function readSavedAuth(raw: string, serverUrl: string): SavedAuth | null {
  try {
    const record = JSON.parse(raw) as Partial<SavedAuth> | null;
    if (record?.version !== 1 || record.serverUrl !== serverUrl ||
        typeof record.accessToken !== 'string' || !record.accessToken ||
        typeof record.refreshToken !== 'string' || !record.refreshToken ||
        typeof record.lastActiveAt !== 'number' || !Number.isSafeInteger(record.lastActiveAt) || record.lastActiveAt <= 0) return null;
    return record as SavedAuth;
  } catch { return null; }
}

function queueAuthWrite(operation: () => Promise<void>): Promise<void> {
  const write = authWrites.then(operation);
  authWrites = write.catch(() => undefined);
  return write;
}

async function recordActivity(client: ApiClient): Promise<void> {
  if (api !== client || !savedAuth) return;
  // An expired session must never renew its local inactivity window.
  if (isExpired(savedAuth.lastActiveAt)) return;
  const now = Date.now();
  savedAuth = { ...savedAuth, lastActiveAt: Math.max(now, savedAuth.lastActiveAt) };
  if (!rememberSignIn) return;
  if (now - lastActivityWrite < ACTIVITY_WRITE_INTERVAL_MS) return;
  lastActivityWrite = now;
  const snapshot = savedAuth;
  const generation = authGeneration;
  try {
    await queueAuthWrite(async () => {
      if (generation === authGeneration && api === client) await secureSet('auth_session', JSON.stringify(snapshot));
    });
  } catch {
    diagnostics.add({ level: 'warn', category: 'auth', message: 'Unable to save recent sign-in activity; it will be retried.' });
  }
}

function makeClient(serverUrl: string): ApiClient {
  let renewal: Promise<boolean> | null = null;
  const client: ApiClient = new ApiClient(serverUrl, () => Promise.resolve(api === client ? accessToken : null), 12_000, () => {
    if (renewal) return renewal;
    if (!refreshToken || api !== client || !savedAuth || isExpired(savedAuth.lastActiveAt)) return Promise.resolve(false);
    const generation = authGeneration;
    const token = refreshToken;
    renewal = (async () => {
      try {
        const result = await client.refresh(token);
        if (currentAuthExpired()) return false;
        return await persistAuth(result, client, generation);
      } finally { renewal = null; }
    })();
    return renewal;
  }, () => recordActivity(client));
  return client;
}

async function persistAuth(result: AuthResult, client: ApiClient, generation: number): Promise<boolean> {
  if (generation !== authGeneration || api !== client) return false;
  const record: SavedAuth = {
    version: 1, serverUrl: client.serverUrl, accessToken: result.accessToken,
    refreshToken: result.refreshToken, lastActiveAt: Date.now()
  };
  await queueAuthWrite(async () => {
    if (generation !== authGeneration || api !== client) return;
    if (rememberSignIn) {
      await secureSet('auth_session', JSON.stringify(record));
      credentialSaved = true;
    } else if (credentialSaved) {
      await secureDelete('auth_session');
      credentialSaved = false;
    }
  });
  if (generation !== authGeneration || api !== client) return false;
  accessToken = result.accessToken;
  refreshToken = result.refreshToken;
  savedAuth = record;
  lastActivityWrite = record.lastActiveAt;
  return true;
}

async function clearAuth(): Promise<number> {
  const generation = ++authGeneration;
  accessToken = null;
  refreshToken = null;
  savedAuth = null;
  rememberSignIn = false;
  await queueAuthWrite(async () => {
    // Remove legacy entries as well. Tokens without an activity timestamp cannot
    // prove that the previous sign-in is within the seven-day window.
    if (credentialSaved) {
      await Promise.all(['auth_session', 'access_token', 'refresh_token'].map(secureDelete));
      credentialSaved = false;
    }
  });
  return generation;
}

function createSessionStore() {
  const store = writable<SessionState>(initial);

  async function authenticate(serverUrl: string, request: (client: ApiClient) => Promise<AuthResult>, success: string, remember: boolean, purpose: EmailCodePurpose = 'login'): Promise<void> {
    const generation = ++authGeneration;
    store.update((state) => ({ ...state, busy: true, error: null }));
    try {
      const client = makeClient(serverUrl);
      api = client;
      accessToken = null;
      refreshToken = null;
      savedAuth = null;
      rememberSignIn = remember;
      const result = await request(client);
      if (!await persistAuth(result, client, generation)) return;
      pendingChallenge = null;
      store.set({ ready: true, busy: false, mode: 'cloud', account: result.account, serverUrl: client.serverUrl, error: null, emailCode: null, guest: null });
      diagnostics.add({ level: 'info', category: 'auth', message: success });
    } catch (error) {
      if (generation !== authGeneration) return;
      if (error instanceof EmailCodeChallenge) {
        api = null;
        pendingChallenge = { serverUrl, token: error.token, remember, purpose };
        store.update((state) => ({ ...state, busy: false, error: null, emailCode: { expiresAt: error.expiresAt, emailHint: error.emailHint, purpose } }));
        diagnostics.add({ level: 'info', category: 'auth', message: purpose === 'register' ? 'Sign-up code emailed' : 'Sign-in from a new computer: code emailed' });
        return;
      }
      const message = error instanceof Error ? error.message : 'Unable to sign in';
      store.update((state) => ({ ...state, busy: false, error: message }));
      throw error;
    }
  }

  return {
    subscribe: store.subscribe,
    client(): ApiClient | null { return api; },
    isInactive(): boolean { return get(store).mode === 'cloud' && savedAuth !== null && isExpired(savedAuth.lastActiveAt); },
    async initialize(serverUrl: string): Promise<void> {
      const generation = ++authGeneration;
      accessToken = null;
      refreshToken = null;
      savedAuth = null;
      rememberSignIn = false;
      api = null;
      store.set({ ...initial, busy: true, serverUrl });
      if (!serverUrl.trim()) {
        store.set({ ...initial, ready: true, serverUrl });
        return;
      }
      try {
        const client = makeClient(serverUrl);
        api = client;
        await authWrites;
        const raw = await secureGet('auth_session');
        if (generation !== authGeneration || api !== client) return;
        credentialSaved = raw !== null;
        if (!raw) {
          store.set({ ...initial, ready: true, serverUrl });
          return;
        }
        const saved = readSavedAuth(raw, client.serverUrl);
        if (!saved || isExpired(saved.lastActiveAt)) {
          const clearedGeneration = await clearAuth();
          if (clearedGeneration === authGeneration) {
            api = null;
            store.set({ ...initial, ready: true, serverUrl, error: 'Your saved sign-in expired. Please sign in again.' });
          }
          return;
        }
        savedAuth = saved;
        rememberSignIn = true;
        lastActivityWrite = saved.lastActiveAt;
        accessToken = saved.accessToken;
        refreshToken = saved.refreshToken;
        // Refresh on reopening so the server also sees use of the saved session.
        const result = await client.refresh(saved.refreshToken);
        if (isExpired(saved.lastActiveAt)) throw new ApiError('Saved sign-in expired', 401, 'session_expired', null);
        if (!await persistAuth(result, client, generation)) return;
        store.set({ ready: true, busy: false, mode: 'cloud', account: result.account, serverUrl: client.serverUrl, error: null, emailCode: null, guest: null });
      } catch (error) {
        if (generation !== authGeneration) return;
        if (error instanceof ApiError && error.status === 401) {
          const clearedGeneration = await clearAuth();
          if (clearedGeneration !== authGeneration) return;
          api = null;
          store.set({ ...initial, ready: true, serverUrl, error: 'Your session expired. Please sign in again.' });
        } else {
          // Temporary network/keychain failure never erases a saved credential.
          store.set({ ...initial, ready: true, serverUrl, error: 'Unable to restore your session. Check your connection and retry.' });
        }
      }
    },
    login(serverUrl: string, email: string, password: string, remember = false): Promise<void> {
      pendingChallenge = null;
      return authenticate(serverUrl, async (client) => {
        try {
          return await client.login(email.trim().toLowerCase(), password, await loginDevice());
        } catch (error) {
          throw emailChallenge(error);
        }
      }, 'Signed in successfully', remember);
    },
    /** Finishes sign-in or sign-up with the 6-digit code from the email. */
    async completeEmailCode(code: string): Promise<void> {
      const pending = pendingChallenge;
      if (!pending) throw new Error('Sign in again to continue.');
      const success = pending.purpose === 'register' ? 'Account created successfully' : 'Signed in successfully';
      try {
        await authenticate(pending.serverUrl, (client) => client.verifyEmailCode(pending.token, code.replace(/[\s-]/g, '')), success, pending.remember, pending.purpose);
      } catch (error) {
        // 401: the code expired, was used or was tried too often; start over.
        if (error instanceof ApiError && error.status === 401) {
          pendingChallenge = null;
          store.update((state) => ({ ...state, emailCode: null, error: 'This code expired. Sign in again.' }));
        } else {
          store.update((state) => ({ ...state, error: null }));
        }
        throw error;
      }
    },
    /** Forgot password: emails a reset code to the address, if it has an account. */
    async forgotPassword(serverUrl: string, email: string, remember = false): Promise<void> {
      const generation = ++authGeneration;
      pendingChallenge = null;
      store.update((state) => ({ ...state, busy: true, error: null }));
      try {
        const result = await makeClient(serverUrl).forgotPassword(email.trim().toLowerCase(), await loginDevice());
        if (generation !== authGeneration) return;
        pendingChallenge = { serverUrl, token: result.challengeToken, remember, purpose: 'reset' };
        store.update((state) => ({ ...state, busy: false, error: null, emailCode: { expiresAt: result.challengeExpiresAt, emailHint: result.emailHint, purpose: 'reset' } }));
        diagnostics.add({ level: 'info', category: 'auth', message: 'Password reset code requested' });
      } catch (error) {
        if (generation === authGeneration) store.update((state) => ({ ...state, busy: false }));
        throw error;
      }
    },
    /** Forgot password, step 1: checks the emailed code. */
    async checkResetCode(code: string): Promise<void> {
      const pending = pendingChallenge;
      if (!pending || pending.purpose !== 'reset') throw new Error('Sign in again to continue.');
      store.update((state) => ({ ...state, busy: true, error: null }));
      try {
        await makeClient(pending.serverUrl).checkResetCode(pending.token, code.replace(/[\s-]/g, ''));
        if (pendingChallenge === pending) store.update((state) => ({ ...state, busy: false }));
      } catch (error) {
        if (pendingChallenge !== pending) throw error;
        if (error instanceof ApiError && error.status === 401) {
          pendingChallenge = null;
          store.update((state) => ({ ...state, busy: false, emailCode: null, error: 'This code expired. Ask for a new reset code.' }));
        } else {
          store.update((state) => ({ ...state, busy: false }));
        }
        throw error;
      }
    },
    /** Sets the new password with the emailed code, then signs in here. */
    async completePasswordReset(code: string, newPassword: string): Promise<void> {
      const pending = pendingChallenge;
      if (!pending || pending.purpose !== 'reset') throw new Error('Sign in again to continue.');
      try {
        await authenticate(pending.serverUrl, (client) => client.resetPassword(pending.token, code.replace(/[\s-]/g, ''), newPassword), 'Password changed. Other computers and phones were signed out.', pending.remember, 'reset');
      } catch (error) {
        if (error instanceof ApiError && error.status === 401) {
          pendingChallenge = null;
          store.update((state) => ({ ...state, emailCode: null, error: 'This code expired. Ask for a new reset code.' }));
        } else {
          store.update((state) => ({ ...state, error: null }));
        }
        throw error;
      }
    },
    /** Emails a new code (the server allows one a minute, five in all). */
    async resendEmailCode(): Promise<void> {
      const pending = pendingChallenge;
      if (!pending) throw new Error('Sign in again to continue.');
      const result = await makeClient(pending.serverUrl).resendEmailCode(pending.token);
      if (pendingChallenge !== pending) return;
      store.update((state) => state.emailCode
        ? { ...state, emailCode: { ...state.emailCode, expiresAt: result.challengeExpiresAt, emailHint: result.emailHint } }
        : state);
    },
    cancelEmailCode(): void {
      pendingChallenge = null;
      store.update((state) => ({ ...state, emailCode: null, error: null, busy: false }));
    },
    /** Joins a support session with a host's code. The token stays in memory only. */
    async startGuest(serverUrl: string, redeem: (client: ApiClient) => Promise<GuestRedemption>): Promise<GuestRedemption> {
      const generation = ++authGeneration;
      store.update((state) => ({ ...state, busy: true, error: null }));
      try {
        const client = makeClient(serverUrl);
        const result = await redeem(client);
        if (generation !== authGeneration) throw new Error('The request was cancelled');
        api = client;
        accessToken = result.accessToken;
        refreshToken = null;
        savedAuth = null;
        rememberSignIn = false;
        pendingChallenge = null;
        store.set({ ...initial, ready: true, mode: 'guest', serverUrl: client.serverUrl,
          guest: { hostName: result.hostName, deviceId: result.deviceId } });
        diagnostics.add({ level: 'info', category: 'auth', message: 'Joined a support session with a code' });
        return result;
      } catch (error) {
        if (generation === authGeneration) store.update((state) => ({ ...state, busy: false }));
        throw error;
      }
    },
    /** Joins a friend's computer with a token scoped to that one session.
     *  The account is kept in memory (and in the keychain) and comes back
     *  with `endGuest`. */
    async startFriend(
      connect: (client: ApiClient) => Promise<GuestRedemption>,
      /** Runs with the account still active, once the request exists (e.g. take Host offline). */
      prepare: () => Promise<void> = () => Promise.resolve()
    ): Promise<GuestRedemption> {
      const current = get(store);
      const accountApi = api;
      if (current.mode !== 'cloud' || !accountApi) throw new Error('Sign in is required');
      store.update((state) => ({ ...state, busy: true, error: null }));
      let result: GuestRedemption;
      try {
        result = await connect(accountApi);
      } catch (error) {
        store.update((state) => ({ ...state, busy: false }));
        throw error;
      }
      // Signed out meanwhile: the unanswered request expires on its own.
      if (api !== accountApi || get(store).mode !== 'cloud') throw new Error('The request was cancelled');
      await prepare().catch(() => undefined);
      if (api !== accountApi || get(store).mode !== 'cloud') throw new Error('The request was cancelled');
      suspended = { api: accountApi, accessToken, refreshToken, savedAuth, rememberSignIn, credentialSaved, state: { ...get(store), busy: false } };
      ++authGeneration;
      api = makeClient(accountApi.serverUrl);
      accessToken = result.accessToken;
      refreshToken = null;
      savedAuth = null;
      store.set({ ...initial, ready: true, mode: 'guest', serverUrl: accountApi.serverUrl,
        guest: { hostName: result.hostName, deviceId: result.deviceId, friend: true } });
      diagnostics.add({ level: 'info', category: 'auth', message: 'Joined a friend\'s computer' });
      return result;
    },
    endGuest(): void {
      if (get(store).mode !== 'guest') return;
      ++authGeneration;
      const previous = suspended;
      suspended = null;
      if (previous) {
        api = previous.api;
        accessToken = previous.accessToken;
        refreshToken = previous.refreshToken;
        savedAuth = previous.savedAuth;
        rememberSignIn = previous.rememberSignIn;
        credentialSaved = previous.credentialSaved;
        store.set(previous.state);
        return;
      }
      api = null;
      accessToken = null;
      const current = get(store);
      store.set({ ...initial, ready: true, serverUrl: current.serverUrl });
    },
    register(serverUrl: string, email: string, password: string, displayName: string, remember = false): Promise<void> {
      pendingChallenge = null;
      return authenticate(serverUrl, async (client) => {
        try {
          return await client.register(email.trim().toLowerCase(), password, displayName, await loginDevice());
        } catch (error) {
          throw emailChallenge(error);
        }
      }, 'Account created successfully', remember, 'register');
    },
    async logout(): Promise<void> {
      const currentApi = api;
      const currentRefresh = refreshToken;
      const generation = ++authGeneration;
      savedAuth = null;
      try {
        if (currentApi) await currentApi.logout(currentRefresh);
      } catch {
        // Explicit sign-out still clears local credentials during an outage.
      }
      if (generation !== authGeneration) return;
      const clearedGeneration = await clearAuth();
      if (clearedGeneration !== authGeneration) return;
      api = null;
      const current = get(store);
      store.set({ ...initial, ready: true, serverUrl: current.serverUrl });
      diagnostics.add({ level: 'info', category: 'auth', message: 'Signed out' });
    }
  };
}

export const session = createSessionStore();
