<script lang="ts">
  import { t, tk, intlLocale } from '../lib/i18n';
  import { canWake, wakeDevice } from '../lib/wakeOnLan';
  import { groupComputers, isOlderRegistration, type Computer } from '../lib/computers';
  import { nativeCompatibilityReason } from '../lib/nativeCompatibility';
  import { requestedStreamOf } from '../lib/streamProfile';
  import { SvelteSet } from 'svelte/reactivity';
  import { onMount } from 'svelte';
  import Icon from '../components/Icon.svelte';
  import StatusPill from '../components/StatusPill.svelte';
  import GettingStarted from '../components/GettingStarted.svelte';
  import NetworkCheck from '../components/NetworkCheck.svelte';
  import type { Device, Page, RuntimeStatus } from '../lib/types';
  import { connection } from '../stores/connection';
  import { diagnostics } from '../stores/diagnostics';
  import { preferences } from '../stores/preferences';
  import { host as hostStore } from '../stores/host';
  import { presence } from '../stores/presence';
  import { session } from '../stores/session';
  import { sharing } from '../stores/sharing';

  let { runtime, navigate }: { runtime: RuntimeStatus; navigate: (page: Page) => void } = $props();
  let devices = $state<Device[]>([]);
  let query = $state('');
  let filter = $state<'all' | 'online' | 'offline' | 'pinned'>('all');
  const filterLabels = { all: tk('All computers'), online: tk('Online'), offline: tk('Offline'), pinned: tk('Pinned') };
  let actionId = $state<string | null>(null);
  let lastUpdated = $state<Date | null>(null);
  let mounted = false;
  let revision = 0;
  let loading = $state(false);
  let error = $state<string | null>(null);
  let editingId = $state<string | null>(null);
  let editingName = $state('');
  let connectingId = $state<string | null>(null);
  let loadInFlight = false;
  let layout = $state<'grid' | 'list'>('grid');
  let wakingId = $state<string | null>(null);
  let wakeNotice = $state<{ id: string; text: string; error: boolean } | null>(null);
  function platformLabel(platform: string): string {
    const value = platform.toLowerCase();
    return value.includes('mac') ? 'macOS' : value.includes('windows') ? 'Windows' : platform;
  }
  function lastSeenLabel(value: string | null): string {
    if (!value) return $t('Not reported');
    const date = new Date(value);
    if (!Number.isFinite(date.getTime())) return $t('Not reported');
    return date.toLocaleDateString($intlLocale, { month: 'short', day: 'numeric' });
  }
  function availabilityLabel(device: Device, blockReason: string | null): string {
    if (!device.online) return device.lastSeenAt ? $t('Last seen {time}', { time: lastSeenLabel(device.lastSeenAt) }) : $t('Waiting for this computer to come online');
    if (device.streaming) return $t('A screen session is in progress');
    if (device.deviceRole === 'client') return $t('Enable Host on this computer to connect');
    return blockReason ? $t('Online') : $t('Available for a connection');
  }
  const remoteDevices = $derived(groupComputers(devices, [$presence.deviceId, $hostStore.deviceId]));
  let showOlder = $state(false);
  const olderCount = $derived(remoteDevices.filter((device) => isOlderRegistration(device)).length);
  const onlineCount = $derived(remoteDevices.filter((device) => device.online).length);
  const pinnedCount = $derived(remoteDevices.filter((device) => device.pinned).length);
  const visibleDevices = $derived(
    remoteDevices
      .filter((device) => showOlder || filter !== 'all' || !isOlderRegistration(device))
      .filter((device) => filter === 'all' || (filter === 'pinned' ? device.pinned : filter === 'online' ? device.online : !device.online))
      .filter((device) => `${device.name} ${device.platform} ${device.gpu ?? ''}`.toLowerCase().includes(query.trim().toLowerCase()))
      .sort((left, right) => Number(right.pinned) - Number(left.pinned) || Number(right.online) - Number(left.online) || left.name.localeCompare(right.name))
  );

  async function loadDevices(showLoading = true): Promise<void> {
    if (loadInFlight) return;
    const client = session.client();
    if (!client) {
      devices = [];
      return;
    }
    loadInFlight = true;
    if (showLoading) loading = true;
    if (showLoading) error = null;
    const currentRevision = revision;
    try {
      const items: Device[] = [];
      const cursors = new SvelteSet<string>();
      let cursor: string | undefined;
      do {
        const response = await client.devices(cursor);
        items.push(...response.items);
        cursor = response.nextCursor ?? undefined;
        if (cursor && cursors.has(cursor)) throw new Error($t('Unable to load more computers. Please refresh.'));
        if (cursor) cursors.add(cursor);
      } while (cursor);
      if (!mounted || currentRevision !== revision) return;
      devices = [...new Map(items.map((device) => [device.id, device])).values()];
      lastUpdated = new Date();
      error = null;
    } catch (caught) {
      if (!mounted || currentRevision !== revision) return;
      error = caught instanceof Error ? caught.message : $t('Unable to load computers');
    } finally {
      if (showLoading) loading = false;
      loadInFlight = false;
    }
  }

  async function connect(device: Device): Promise<void> {
    const client = session.client();
    const requesterDeviceId = $presence.deviceId;
    if (!client || !requesterDeviceId || connectionBlockReason(device)) return;
    error = null;
    connectingId = device.id;
    try {
      const created = await client.createSession(
        device.id,
        requesterDeviceId,
        $preferences.networkMode,
        $preferences.stream.profile,
        $preferences.stream.codec,
        'control',
        requestedStreamOf($preferences.stream),
        $preferences.stream.ultraLowLatency
      );
      if (!mounted || client !== session.client()) {
        await client.disconnectSession(created.id).catch(() => undefined);
        return;
      }
      connection.begin(created);
      navigate('session');
    } catch (caught) {
      error = caught instanceof Error ? caught.message : $t('Unable to request a connection');
    } finally {
      connectingId = null;
    }
  }

  function connectionBlockReason(device: Device): string | null {
    if ($connection.preparing) return $t('Wait for the current connection attempt to finish cleaning up');
    if ($connection.session && ['pending', 'accepted', 'connecting', 'connected'].includes($connection.session.status)) return $t('Finish your current session before connecting to another computer');
    const compatibilityError = nativeCompatibilityReason(runtime, device, $preferences.stream.codec);
    if (compatibilityError) return compatibilityError;
    if (!device.online) return $t('This computer is offline');
    if (device.streaming) return $t('This computer is already streaming');
    if (runtime.capabilities.clientEngine.state !== 'available') return runtime.capabilities.clientEngine.reason ?? $t('Install the desktop app to connect');
    if (!$presence.online || !$presence.deviceId) return $presence.error ?? $t('This computer is not registered with the server yet');

    const nativeCompatible =
      runtime.capabilities.nativeDirect.state === 'available' &&
      device.capabilities.nativeTransport &&
      device.route !== null &&
      $presence.routeAddress !== null;
    const relayCompatible =
      runtime.capabilities.nativeDirect.state === 'available' &&
      device.capabilities.nativeTransport;
    if ($preferences.networkMode === 'relay' && !relayCompatible) return $t('Update Sanser on both computers to use relay');
    if ($preferences.networkMode === 'direct' && !nativeCompatible) return $t('A direct connection is unavailable. Try Auto in Settings.');
    if (!nativeCompatible && !relayCompatible) return $t('These computers cannot connect with the current settings');
    return null;
  }

  async function wake(device: Computer): Promise<void> {
    if (wakingId) return;
    wakingId = device.id;
    wakeNotice = null;
    try {
      const result = await wakeDevice(device);
      wakeNotice = result.sameLan && result.packetsSent > 0
        ? { id: device.id, text: tk('Wake signal sent. The computer may take up to a minute to come online.'), error: false }
        : { id: device.id, text: tk('This computer is not on the same local network. Wake-on-LAN only works between computers on one LAN.'), error: true };
      if (!result.sameLan) return;
      // Pick up the host as soon as it registers again.
      window.setTimeout(() => { if (mounted) void loadDevices(false); }, 15_000);
    } catch (caught) {
      wakeNotice = { id: device.id, text: caught instanceof Error ? caught.message : tk('Unable to send the wake signal'), error: true };
    } finally {
      wakingId = null;
    }
  }

  async function togglePin(device: Computer): Promise<void> {
    const client = session.client();
    if (!client || actionId) return;
    actionId = device.id;
    revision += 1;
    error = null;
    try {
      for (const id of device.memberIds) {
        const updated = await client.pinDevice(id, !device.pinned);
        devices = devices.map((item) => item.id === id ? updated : item);
      }
    } catch (caught) {
      error = caught instanceof Error ? caught.message : $t('Unable to update pin');
    } finally { actionId = null; revision += 1; }
  }

  // The desktop web view has no window.confirm (it answers "no" silently),
  // so a risky menu item shows its question and asks for a second click.
  let armed = $state<string | null>(null);
  let armedTimer: number | null = null;
  function confirmed(key: string): boolean {
    if (armedTimer !== null) window.clearTimeout(armedTimer);
    if (armed === key) { armed = null; armedTimer = null; return true; }
    armed = key;
    armedTimer = window.setTimeout(() => { armed = null; armedTimer = null; }, 6_000);
    return false;
  }

  async function toggleTrust(device: Computer): Promise<void> {
    const requesterId = device.requesterId;
    if (!requesterId) return;
    const trusted = $preferences.trustedDeviceIds.includes(requesterId);
    if (!trusted && !confirmed(`trust:${device.id}`)) return;
    try {
      const trustedDeviceIds = trusted
        ? $preferences.trustedDeviceIds.filter((id) => id !== requesterId)
        : [...new Set([...$preferences.trustedDeviceIds, requesterId])];
      await preferences.save({ ...$preferences, trustedDeviceIds });
    } catch (caught) {
      error = caught instanceof Error ? caught.message : $t('Unable to update unattended-access trust');
    }
  }

  function beginRename(device: Device): void {
    editingId = device.id;
    editingName = device.name;
  }

  async function saveRename(device: Computer): Promise<void> {
    const client = session.client();
    const name = editingName.trim();
    if (!client || actionId) return;
    if (!name || name.length > 80) { error = $t('Use a computer name between 1 and 80 characters.'); return; }
    actionId = device.id;
    revision += 1;
    error = null;
    try {
      for (const id of device.memberIds) {
        const updated = await client.renameDevice(id, name);
        devices = devices.map((item) => item.id === id ? updated : item);
      }
      editingId = null;
    } catch (caught) {
      error = caught instanceof Error ? caught.message : $t('Unable to rename computer');
    } finally { actionId = null; revision += 1; }
  }

  async function remove(device: Computer): Promise<void> {
    const client = session.client();
    if (!client || actionId || !confirmed(`remove:${device.id}`)) return;
    actionId = device.id;
    revision += 1;
    error = null;
    try {
      for (const id of device.memberIds) {
        await client.removeDevice(id);
        devices = devices.filter((item) => item.id !== id);
      }
    } catch (caught) {
      error = caught instanceof Error ? caught.message : $t('Unable to remove computer');
    } finally { actionId = null; revision += 1; }
  }

  function inspect(device: Device): void {
    diagnostics.add({
      level: 'info',
      category: 'network',
      message: `Opened diagnostics for ${device.name}`,
      details: { latencyMs: device.latencyMs, route: device.route, online: device.online }
    });
    navigate('diagnostics');
  }

  onMount(() => {
    mounted = true;
    void loadDevices();
    const timer = window.setInterval(() => {
      if (document.visibilityState === 'visible') void loadDevices(false);
    }, 5_000);
    return () => { mounted = false; window.clearInterval(timer); };
  });
</script>

<section class="page computers-page">
  <header class="page-header">
    <div><h1>{$t('Your computers')}<span class="heading-count" aria-hidden="true">{remoteDevices.length}</span></h1><p>{$t('Choose a computer to connect.')} <span class="online-summary"><i aria-hidden="true"></i>{$t('{count} online', { count: onlineCount })}</span></p></div>
    <div class="button-row"><button class="button" onclick={() => { void loadDevices(); void sharing.refresh(); }} disabled={loading}><Icon name="refresh" />{loading ? $t('Refreshing…') : $t('Refresh')}</button><button class="button primary" onclick={() => navigate('host')}><Icon name="host" />{$t('Share this computer')}</button></div>
  </header>

  {#if $connection.session && ['pending', 'accepted', 'connecting', 'connected'].includes($connection.session.status)}
    <div class="session-banner"><span><i></i>{$connection.engineRunning ? $t('Your remote window is open') : $t('A connection is in progress')}</span><button class="button small" onclick={() => navigate('session')}>{$t('Return to session →')}</button></div>
  {/if}

  <GettingStarted
    hasOtherDevice={remoteDevices.length > 0}
    hostReachable={$hostStore.online || remoteDevices.some((device) => device.online && device.deviceRole !== 'client')}
    connected={$connection.engineRunning}
    hostAlwaysReady={$preferences.host.autoOnline}
    {navigate}
  />
  <NetworkCheck compact />

  {#if $presence.error && !$presence.online && runtime.capabilities.clientEngine.state === 'available'}
    <div class="notice warning registration-notice" role="status"><span><strong>{$t('This computer is not ready to connect.')}</strong> {$t($presence.error)}</span><button class="button small" disabled={$presence.busy} onclick={() => presence.start(runtime)}>{$t('Retry registration')}</button></div>
  {/if}
  <div class="computer-toolbar">
    <label class="search-box"><Icon name="search" /><input type="search" bind:value={query} placeholder={$t('Search computers')} aria-label={$t('Search computers')} /></label>
    <div class="filter-tabs" role="group" aria-label={$t('Computer status')}>
      {#each ['all', 'online', 'offline', 'pinned'] as option}
        <button class:active={filter === option} aria-pressed={filter === option} onclick={() => (filter = option as typeof filter)}>{$t(filterLabels[option as keyof typeof filterLabels])}<span class="filter-count">{option === 'all' ? remoteDevices.length : option === 'online' ? onlineCount : option === 'pinned' ? pinnedCount : remoteDevices.length - onlineCount}</span></button>
      {/each}
    </div>
    <div class="layout-switch" role="group" aria-label={$t('Computer layout')}><button class:active={layout === 'grid'} aria-pressed={layout === 'grid'} aria-label={$t('Card view')} onclick={() => layout = 'grid'}><Icon name="grid" /></button><button class:active={layout === 'list'} aria-pressed={layout === 'list'} aria-label={$t('List view')} onclick={() => layout = 'list'}><Icon name="list" /></button></div>
  </div>

  {#if error}<div class="notice error" role="alert">{$t(error)}</div>{/if}
  {#if loading && devices.length === 0}
    <div class="grid two computer-grid" aria-label={$t('Loading computers')}><div class="skeleton"></div><div class="skeleton"></div></div>
  {:else if visibleDevices.length === 0}
    <div class="card empty">
      <div><div class="empty-mark"><Icon name="computers" /></div><h2>{remoteDevices.length === 0 ? $t('Add your first remote computer') : $t('No matching computers')}</h2><p>{remoteDevices.length === 0 ? $t('Install Sanser on a Windows PC or Mac and bring it online with this account.') : $t('Try another search or status filter.')}</p>{#if remoteDevices.length > 0}<button class="button" onclick={() => { query = ''; filter = 'all'; }}>{$t('Clear filters')}</button>{:else}<button class="button primary" onclick={() => navigate(runtime.capabilities.hostEngine.state === 'available' ? 'host' : 'about')}>{$t('Set up your workspace →')}</button>{/if}</div>
    </div>
  {:else}
    <div class="grid two computer-grid" class:computer-list={layout === 'list'}>
      {#each visibleDevices as device (device.id)}
        {@const blockReason = connectionBlockReason(device)}
        <article class="card computer-card" class:device-online={device.online}>
          <div class="computer-top">
            <div class="device-glyph" class:windows-device={platformLabel(device.platform) === 'Windows'}><Icon name={platformLabel(device.platform) === 'macOS' ? 'laptop' : platformLabel(device.platform) === 'Windows' ? 'windows' : 'monitor'} /></div>
            <div class="computer-title">
              {#if editingId === device.id}
                <form onsubmit={(event) => { event.preventDefault(); void saveRename(device); }} class="rename-form">
                  <input class="input" bind:value={editingName} maxlength="80" aria-label={$t('Computer name')} />
                  <button class="button small" type="submit" disabled={actionId !== null || !editingName.trim()}>{$t('Save')}</button>
                  <button class="button small ghost" type="button" onclick={() => (editingId = null)}>{$t('Cancel')}</button>
                </form>
              {:else}
                <div><h2>{device.name}</h2><p>{platformLabel(device.platform)}<span class="device-id" title={$t('Computer ID')}>{(device.computerId ?? device.id).slice(0, 6).toUpperCase()}</span>{#if device.deviceRole === 'client'}<span>{$t('Sharing is off')}</span>{/if}</p></div>
              {/if}
            </div>
            <StatusPill state={device.online ? 'online' : 'offline'} label={device.streaming ? $t('Streaming') : device.online ? $t('Online') : $t('Offline')} />
          </div>
          <div class="device-availability"><span class="device-last-seen">{availabilityLabel(device, blockReason)}</span>{#if device.requesterId && $preferences.trustedDeviceIds.includes(device.requesterId)}<span class="trusted-label">{$t('Trusted')}</span>{/if}</div>
          <div class="computer-actions">
            {#if canWake(device)}
              <button class="button primary" disabled={wakingId !== null} title={$t('Send a Wake-on-LAN signal. Works only from a computer on the same local network.')} onclick={() => wake(device)}>{wakingId === device.id ? $t('Waking…') : $t('Wake')}<Icon name="refresh" /></button>
            {:else}
              <button class="button primary" disabled={blockReason !== null || connectingId !== null} title={blockReason ?? $t('Request a secure session')} onclick={() => connect(device)}>{connectingId === device.id ? $t('Requesting…') : $t('Connect')}<Icon name="arrow" /></button>
            {/if}
            <button class="button small ghost" disabled={actionId !== null} aria-pressed={device.pinned} onclick={() => togglePin(device)}><Icon name="pin" />{device.pinned ? $t('Pinned') : $t('Pin')}</button>
            <details class="device-menu">
              <summary class="button small ghost" aria-label={`Manage ${device.name}`}><Icon name="more" /></summary>
              <div class="device-menu-items">
                <button disabled={actionId !== null} onclick={() => beginRename(device)}>{$t('Rename computer')}</button>
                <button onclick={() => inspect(device)}>{$t('View diagnostics')}</button>
                {#if runtime.capabilities.hostEngine.state === 'available' && device.requesterId}<button disabled={actionId !== null} onclick={() => toggleTrust(device)}>{$preferences.trustedDeviceIds.includes(device.requesterId) ? $t('Revoke trust') : armed === `trust:${device.id}` ? $t('Click again to trust') : $t('Trust device')}</button>{/if}
                <button class="danger-text" disabled={actionId !== null || device.streaming} onclick={() => remove(device)}>{armed === `remove:${device.id}` ? $t('Click again to remove') : $t('Remove computer')}</button>
                {#if armed === `trust:${device.id}`}<p class="menu-note" role="alert">{$t('Trust “{name}” for unattended access? Requests from this device may be accepted automatically by this host.', { name: device.name })}</p>
                {:else if armed === `remove:${device.id}`}<p class="menu-note" role="alert">{$t('Remove “{name}” from your account?', { name: device.name })}</p>{/if}
              </div>
            </details>
          </div>
          {#if blockReason && blockReason !== $t('This computer is offline')}<div class="connect-reason"><Icon name="about" /><span>{blockReason}</span></div>{/if}
          {#if wakeNotice?.id === device.id}<div class="connect-reason" class:danger-text={wakeNotice.error} role="status"><Icon name="about" /><span>{$t(wakeNotice.text)}</span></div>
          {:else if canWake(device)}<div class="connect-reason"><Icon name="about" /><span>{$t('Wake works only when this computer is on the same local network.')}</span></div>{/if}

        </article>
      {/each}
    </div>
  {/if}
  {#if olderCount > 0 && filter === 'all'}
    <details class="card card-body archived-computers" bind:open={showOlder}>
      <summary>{$t('Older offline registrations ({count})', { count: olderCount })}</summary>
      <p>{$t('These entries were saved by earlier versions. They cannot be identified reliably until those computers reconnect. Use Rename or Remove computer to organize them.')}</p>
    </details>
  {/if}
  <footer class="workspace-footer"><span role="status">{lastUpdated ? $t('Updated {time}', { time: lastUpdated.toLocaleTimeString($intlLocale, { hour: '2-digit', minute: '2-digit' }) }) : $t('Waiting for server')}</span></footer>
</section>
