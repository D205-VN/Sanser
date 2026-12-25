import { invoke } from '@tauri-apps/api/core';
import type { BlockedApp, DiagnosticsExport, EngineKind, EngineStatus, LaunchEngineRequest, OpenWindowRegion, Preferences, RuntimeStatus, SharingPeerVideoStatus, WakeInterface, WakeResult } from './types';
import { PROTOCOL_VERSION, SANSER_VERSION, unavailableCapability } from './types';

export function isTauriRuntime(): boolean {
  return '__TAURI_INTERNALS__' in window;
}

export interface WindowsUacStatus { available: boolean; enabled: boolean; ready: boolean }
export async function windowsUacStatus(): Promise<WindowsUacStatus> {
  return isTauriRuntime() ? invoke<WindowsUacStatus>('windows_uac_status') : { available: false, enabled: false, ready: false };
}
export async function configureWindowsUac(enabled: boolean): Promise<WindowsUacStatus> {
  if (!isTauriRuntime()) throw new Error('UAC support requires the packaged Windows app');
  return invoke<WindowsUacStatus>('configure_windows_uac', { enabled });
}

export interface LoginItemStatus { available: boolean; enabled: boolean }
export async function loginItemStatus(): Promise<LoginItemStatus> {
  return isTauriRuntime() ? invoke<LoginItemStatus>('login_item_status') : { available: false, enabled: false };
}
export async function setLoginItem(enabled: boolean): Promise<LoginItemStatus> {
  if (!isTauriRuntime()) throw new Error('Start at login requires the Sanser desktop app');
  return invoke<LoginItemStatus>('set_login_item', { enabled });
}

export interface LoginDevice {
  installationId: string;
  deviceName: string;
  platform: string;
}

export async function loginDevice(): Promise<LoginDevice> {
  if (isTauriRuntime()) return invoke<LoginDevice>('get_login_device');
  const key = 'sanser.login-installation.v1';
  let installationId = localStorage.getItem(key);
  if (!installationId || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(installationId)) {
    installationId = crypto.randomUUID();
    localStorage.setItem(key, installationId);
  }
  return { installationId, deviceName: 'Sanser browser', platform: 'browser-development' };
}

export async function runtimeStatus(): Promise<RuntimeStatus> {
  if (isTauriRuntime()) return invoke<RuntimeStatus>('get_runtime_status');

  const unavailable = unavailableCapability('Requires the packaged Sanser desktop app');
  return {
    platform: 'browser-development',
    version: SANSER_VERSION,
    protocolVersion: PROTOCOL_VERSION,
    capabilities: {
      desktopShell: unavailable,
      secureStorage: unavailable,
      hostEngine: unavailable,
      clientEngine: unavailable,
      webRtc: unavailableCapability('Native WebRTC backend is not installed', 'planned'),
      nativeDirect: unavailableCapability('Authenticated native direct engine is not installed'),
      nativeSnv2: unavailableCapability('SNV2 engine is not installed'),
      gamepad: unavailableCapability('Native gamepad input is not installed', 'planned'),
      clipboard: unavailableCapability('Clipboard sharing is not installed', 'planned'),
      p2pV2: unavailableCapability('P2P transport is not installed')
    },
    engines: [
      { kind: 'host', installed: false, running: false, processId: null, lastError: null },
      { kind: 'client', installed: false, running: false, processId: null, lastError: null }
    ]
  };
}

export async function loadNativePreferences(): Promise<Preferences | null> {
  return isTauriRuntime() ? invoke<Preferences | null>('load_preferences') : null;
}

export async function saveNativePreferences(preferences: Preferences): Promise<void> {
  if (isTauriRuntime()) await invoke('save_preferences', { preferences });
}

const allowedSecretKeys = new Set(['auth_session', 'access_token', 'refresh_token', 'device_identity']);

function assertSecretKey(key: string): void {
  if (!allowedSecretKeys.has(key)) throw new Error('Unsupported secure storage key');
}

export async function secureGet(key: string): Promise<string | null> {
  assertSecretKey(key);
  if (isTauriRuntime()) return invoke<string | null>('secure_get', { key });
  return sessionStorage.getItem(`sanser:${key}`);
}

export async function secureSet(key: string, value: string): Promise<void> {
  assertSecretKey(key);
  if (isTauriRuntime()) {
    await invoke('secure_set', { key, value });
    return;
  }
  sessionStorage.setItem(`sanser:${key}`, value);
}

export async function secureDelete(key: string): Promise<void> {
  assertSecretKey(key);
  if (isTauriRuntime()) {
    await invoke('secure_delete', { key });
    return;
  }
  sessionStorage.removeItem(`sanser:${key}`);
}

/** Lets a release check confirm the built app starts; a no-op otherwise. */
export async function reportStartup(ok: boolean, message?: string): Promise<void> {
  if (!isTauriRuntime()) return;
  await invoke('report_startup', { ok, message: message ?? null }).catch(() => undefined);
}

export async function launchEngine(request: LaunchEngineRequest): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Native engine requires the Sanser desktop app');
  await invoke('launch_engine', { request });
}

export async function addSharingPeer(request: LaunchEngineRequest): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Native sharing requires the Sanser desktop app');
  await invoke('sharing_engine_add_peer', { request });
}

export async function removeSharingPeer(sharingId: string, viewerId: string): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Native sharing requires the Sanser desktop app');
  await invoke('sharing_engine_remove_peer', { sharingId, viewerId });
}

export async function sharingPeerStatus(sharingId: string): Promise<SharingPeerVideoStatus[]> {
  return isTauriRuntime() ? invoke<SharingPeerVideoStatus[]>('sharing_engine_peer_status', { sharingId }) : [];
}

export async function stopEngine(kind: EngineKind, sessionId?: string): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Native engine requires the Sanser desktop app');
  await invoke('stop_engine', { kind, sessionId });
}

export async function setViewerAudio(sessionId: string, muted: boolean): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Native audio requires the Sanser desktop app');
  await invoke('set_viewer_audio', { sessionId, muted });
}

export interface FileTransfer {
  id: string;
  name: string;
  size: number;
  bytes: number;
  state: 'offered' | 'sending' | 'receiving' | 'verifying' | 'completed' | 'cancelled';
  error: string | null;
  savedPath: string | null;
}
export interface FileTransferStatus { available: boolean; incoming: FileTransfer | null; outgoing: FileTransfer | null }
export type FileTransferAction =
  | { operation: 'offer'; name: string; size: number }
  | { operation: 'accept' | 'finish' | 'cancel'; id: string }
  | { operation: 'chunk'; id: string; offset: number; bytes: number[] };
export async function sessionFileStatus(kind: EngineKind, sessionId: string): Promise<FileTransferStatus> {
  return isTauriRuntime() ? invoke<FileTransferStatus>('session_file_status', { kind, sessionId }) : { available: false, incoming: null, outgoing: null };
}
export async function sessionFileAction(kind: EngineKind, sessionId: string, action: FileTransferAction): Promise<FileTransferStatus> {
  if (!isTauriRuntime()) throw new Error('File transfer requires the Sanser desktop app');
  return invoke<FileTransferStatus>('session_file_action', { kind, sessionId, action });
}

export async function engineStatus(kind: EngineKind): Promise<EngineStatus> {
  if (isTauriRuntime()) return invoke<EngineStatus>('get_engine_status', { kind });
  return { kind, installed: false, running: false, processId: null, lastError: null };
}
export interface SessionUserCapabilities { unicodeInput: boolean; clipboard: boolean; localClipboard: boolean }
export type SessionUserOperation = 'text' | 'clipboard-read' | 'clipboard-write' | 'clipboard-local-read' | 'clipboard-local-write';
export async function sessionUserCapabilities(sessionId: string): Promise<SessionUserCapabilities> {
  return isTauriRuntime() ? invoke('session_user_capabilities', { sessionId }) : { unicodeInput: false, clipboard: false, localClipboard: false };
}
export async function sessionUserAction(sessionId: string, operation: SessionUserOperation, text = ''): Promise<string> {
  if (!isTauriRuntime()) throw new Error('Text controls require the Sanser desktop app');
  return invoke('session_user_action', { sessionId, operation, text });
}

/** CPU, memory and main screen as the system reports them; empty outside the app. */
export interface MachineInfo {
  cpuModel?: string;
  cpuCores?: number;
  memoryGb?: number;
  gpu?: string;
  displayWidth?: number;
  displayHeight?: number;
  refreshHz?: number;
}
export async function machineInfo(): Promise<MachineInfo> {
  return isTauriRuntime() ? invoke<MachineInfo>('machine_info') : {};
}

/** Host-validated display list; `available` stays false for older hosts and shares. */
export interface SessionDisplay { index: number; width: number; height: number; primary: boolean }
export interface SessionDisplays { available: boolean; selected: number; displays: SessionDisplay[] }
export async function sessionDisplays(sessionId: string): Promise<SessionDisplays> {
  return isTauriRuntime() ? invoke('session_displays', { sessionId }) : { available: false, selected: 0, displays: [] };
}
export async function selectSessionDisplay(sessionId: string, index: number): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Display switching requires the Sanser desktop app');
  await invoke('select_session_display', { sessionId, index });
}

export interface RouteRecoveryEvidence {
  cause: 'peer-timeout' | 'relay-lost' | 'control-unresponsive' | 'sustained-wire-delay' | 'application-delay';
  automaticAttempts: number;
  stableMs: number;
  evidenceAgeMs: number;
  controlSilenceMs?: number;
  probeSamples?: number;
  probeMedianMs?: number;
  wireRttMs?: number;
  elevatedSamples?: number;
}
export interface RouteRecoveryPlan {
  action: 'observe' | 'reconnect' | 'manual';
  delayMs: number;
  reason: string;
}
export async function routeRecoveryPlan(request: RouteRecoveryEvidence): Promise<RouteRecoveryPlan> {
  return isTauriRuntime() ? invoke<RouteRecoveryPlan>('route_recovery_plan', { request })
    : { action: 'observe', delayMs: 0, reason: 'desktop-required' };
}

/** This computer's wired/Wi-Fi adapters that can receive a Wake-on-LAN packet. */
export async function wakeOnLanInterfaces(): Promise<WakeInterface[]> {
  if (!isTauriRuntime()) return [];
  return invoke<WakeInterface[]>('get_wake_on_lan_interfaces');
}

/** Regular apps running on this computer, for the blocked-apps picker. */
/** Exam mode: keep only these apps in front (macOS bundle ids or Windows file names). */
export async function examGuardApply(
  allowedApps: string[],
  blockAi: boolean,
  paused: boolean,
  blockNetwork = false,
  serverUrl?: string
): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Exam mode requires the Sanser desktop app');
  await invoke('exam_guard_apply', { settings: { allowedApps, blockAi, blockNetwork, serverUrl, paused } });
}
export interface ExamGuardReport {
  running: boolean;
  foregroundApp: string | null;
  network?: 'firewall' | 'proxy' | 'off' | null;
  violations: {
    kind: 'left-app' | 'ai-app' | 'ai-site' | 'ai-cli' | 'ai-extension' | 'network-changed' | 'network-failed' | 'guard-failed';
    detail: string;
  }[];
}
export async function examGuardReport(): Promise<ExamGuardReport> {
  if (!isTauriRuntime()) return { running: false, foregroundApp: null, network: null, violations: [] };
  return invoke<ExamGuardReport>('exam_guard_report');
}
export async function examGuardStop(): Promise<void> {
  if (isTauriRuntime()) await invoke('exam_guard_stop');
}
export async function examCaptureScreen(large: boolean): Promise<string> {
  if (!isTauriRuntime()) throw new Error('Screenshots require the Sanser desktop app');
  return invoke<string>('exam_capture_screen', { large });
}

export async function listRunningApps(): Promise<BlockedApp[]> {
  if (!isTauriRuntime()) return [];
  return invoke<BlockedApp[]>('list_running_apps');
}

export async function listOpenWindows(): Promise<OpenWindowRegion[]> {
  if (!isTauriRuntime()) return [];
  return invoke<OpenWindowRegion[]>('list_open_windows');
}

/** Whether the blocked app list in the preferences file is the one saved in Sanser. */
export async function blockedAppsTrusted(ids: string[]): Promise<boolean> {
  if (!isTauriRuntime()) return true;
  return invoke<boolean>('blocked_apps_trusted', { ids });
}

/** Records the blocked app list just saved or confirmed in Sanser (secure storage). */
export async function protectBlockedApps(ids: string[]): Promise<void> {
  if (!isTauriRuntime()) return;
  await invoke('protect_blocked_apps', { ids });
}

/** Broadcasts a magic packet from this computer; only reaches hosts on the same LAN. */
export async function sendWakeOnLan(targets: WakeInterface[]): Promise<WakeResult> {
  if (!isTauriRuntime()) throw new Error('Wake-on-LAN requires the Sanser desktop app');
  return invoke<WakeResult>('send_wake_on_lan', { targets });
}

export async function getLocalRouteAddress(serverUrl: string): Promise<string | null> {
  if (!isTauriRuntime()) return null;
  return invoke<string | null>('get_local_route_address', { serverUrl });
}

export interface RelayStartRequest {
  kind: Extract<EngineKind, 'host' | 'client'>;
  serverUrl: string;
  sessionId: string;
  deviceId: string;
  peerDeviceId: string;
  accessToken: string;
  sessionCredential: string;
  preferredEnginePort?: number;
  sharingId?: string;
}

export interface RelayStartResult {
  transport?: 'udp' | 'wss';
  enginePort: number;
  proxyPort: number;
}

export async function startRelay(request: RelayStartRequest): Promise<RelayStartResult> {
  if (!isTauriRuntime()) throw new Error('Media relay requires the Sanser desktop app');
  return invoke<RelayStartResult>('relay_start', { request });
}

export async function stopRelay(kind: Extract<EngineKind, 'host' | 'client'>, sessionId?: string): Promise<void> {
  if (isTauriRuntime()) await invoke('relay_stop', { kind, sessionId });
}

export async function relayPeerFailure(kind: 'host' | 'client', sessionId: string): Promise<string | null> {
  if (!isTauriRuntime()) return null;
  return invoke('relay_peer_failure', { kind, sessionId });
}

export async function exportDiagnostics(contents: string): Promise<DiagnosticsExport> {
  if (isTauriRuntime()) return invoke<DiagnosticsExport>('export_diagnostics', { contents });

  const blob = new Blob([contents], { type: 'application/json' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = `sanser-diagnostics-${new Date().toISOString().replaceAll(':', '-')}.json`;
  link.click();
  URL.revokeObjectURL(url);
  return { path: link.download };
}


export interface GroupVoiceScope { kind: 'host' | 'client'; sharingId: string; sessionId?: string }
export interface GroupVoiceStatus { floatingControls?: boolean; joined: boolean; microphone: boolean; deafened: boolean; capture: boolean; code: string }
export async function setGroupVoice(scope: GroupVoiceScope, consent: Pick<GroupVoiceStatus, 'joined' | 'microphone' | 'deafened'>): Promise<void> {
  if (!isTauriRuntime()) throw new Error('Group voice requires the Sanser desktop app');
  await invoke('set_group_voice', { ...scope, ...consent });
}
export async function groupVoiceStatus(scope: GroupVoiceScope): Promise<GroupVoiceStatus> {
  if (!isTauriRuntime()) throw new Error('Group voice requires the Sanser desktop app');
  return invoke<GroupVoiceStatus>('get_group_voice_status', { ...scope });
}
