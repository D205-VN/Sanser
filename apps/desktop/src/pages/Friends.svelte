<script lang="ts">
  import { t, tk } from '../lib/i18n';
  import { onMount } from 'svelte';
  import Icon from '../components/Icon.svelte';
  import FriendRegionModal from '../components/FriendRegionModal.svelte';
  import StatusPill from '../components/StatusPill.svelte';
  import { normalizeFriendCode, regionSummary, shareLevel, shareableComputers, sharedRegion, sortFriends, type ShareLevel } from '../lib/friends';
  import type { Device, Friend, FriendComputer, RuntimeStatus, SharedRegion } from '../lib/types';
  import { connection } from '../stores/connection';
  import { host } from '../stores/host';
  import { preferences } from '../stores/preferences';
  import { presence } from '../stores/presence';
  import { session } from '../stores/session';
  import { sharing } from '../stores/sharing';

  let { runtime }: { runtime: RuntimeStatus } = $props();
  let code = $state('');
  let friends = $state<Friend[]>([]);
  let myComputers = $state<Device[]>([]);
  let localComputerId = $state<string | null>(null);
  let editingRegion = $state<{ friendId: string; deviceId: string } | null>(null);
  let theirComputers = $state<Record<string, FriendComputer[]>>({});
  let friendCode = $state('');
  let loading = $state(true);
  let error = $state<string | null>(null);
  let notice = $state<string | null>(null);
  let busyId = $state<string | null>(null);
  let copied = $state(false);
  let mounted = false;
  // Read through a call so each check after an await sees the current value.
  const alive = (): boolean => mounted;
  const sorted = $derived(sortFriends(friends));
  const canAdd = $derived(normalizeFriendCode(code) !== null);
  const inSession = $derived($connection.session !== null && ['pending', 'accepted', 'connecting', 'connected'].includes($connection.session.status));
  const levels: { value: ShareLevel; label: string }[] = [
    { value: 'none', label: tk('Not shared') },
    { value: 'view', label: tk('View only') },
    { value: 'control', label: tk('View and control') }
  ];

  function message(caught: unknown, fallback: string): string {
    return caught instanceof Error ? caught.message : fallback;
  }

  async function load(quiet = false): Promise<void> {
    const client = session.client();
    if (!client) return;
    if (!quiet) error = null;
    try {
      const [overview, devices] = await Promise.all([client.friends(), client.devices()]);
      if (!alive()) return;
      friendCode = overview.code;
      friends = overview.friends;
      localComputerId = devices.items.find((item) => item.id === $presence.deviceId)?.computerId ?? null;
      myComputers = shareableComputers(devices.items);
      const accepted = overview.friends.filter((friend) => friend.state === 'accepted');
      const lists = await Promise.all(accepted.map((friend) => client.friendComputers(friend.id).catch(() => [] as FriendComputer[])));
      if (!alive()) return;
      theirComputers = Object.fromEntries(accepted.map((friend, index) => [friend.id, lists[index] ?? []]));
    } catch (caught) {
      if (mounted && !quiet) error = message(caught, $t('Unable to load friends'));
    } finally {
      if (mounted) loading = false;
    }
  }

  async function act(id: string, action: () => Promise<unknown>, done?: string): Promise<void> {
    if (busyId) return;
    busyId = id;
    error = null;
    notice = null;
    try {
      await action();
      if (done) notice = done;
      await load(true);
    } catch (caught) {
      error = message(caught, $t('Something went wrong. Please try again.'));
    } finally {
      busyId = null;
    }
  }

  function add(event: SubmitEvent): void {
    event.preventDefault();
    const client = session.client();
    if (!client || !canAdd) return;
    void act('add', async () => {
      const friend = await client.addFriend(code);
      code = '';
      notice = friend.state === 'accepted' ? $t('You and {name} are now friends.', { name: friend.name }) : $t('Request sent to {name}. They need to accept it.', { name: friend.name });
    });
  }

  function remove(friend: Friend): void {
    const client = session.client();
    if (!client) return;
    const question = friend.state === 'accepted'
      ? $t('Remove {name} from your friends? Computers you share stop being shared both ways, and any connection between you ends.', { name: friend.name })
      : null;
    if (question && !window.confirm(question)) return;
    void act(friend.id, () => client.removeFriend(friend.id));
  }

  function setLevel(friend: Friend, device: Device, level: ShareLevel): void {
    const client = session.client();
    if (!client) return;
    const region = level !== 'none' ? sharedRegion(friend, device.id) : null;
    void act(`${friend.id}:${device.id}`, () => client.setFriendAccess(friend.id, device.id, level !== 'none', level === 'control', region));
  }

  function isThisComputer(device: Device): boolean {
    return device.id === $host.deviceId || (localComputerId !== null && device.computerId === localComputerId);
  }

  function saveRegion(friend: Friend, device: Device, region: SharedRegion | null): void {
    const client = session.client();
    const level = shareLevel(friend, device.id);
    if (!client || level === 'none') return;
    void act(
      `${friend.id}:${device.id}:region`,
      async () => {
        await client.setFriendAccess(friend.id, device.id, true, level === 'control', region);
        editingRegion = null;
      },
      region
        ? $t('Shared working region saved for {name} on {computer}.', { name: friend.name, computer: device.name })
        : $t('Full screen restored for {name} on {computer}.', { name: friend.name, computer: device.name })
    );
  }

  async function copyCode(): Promise<void> {
    try {
      await navigator.clipboard.writeText(friendCode);
      copied = true;
      window.setTimeout(() => { copied = false; }, 2_000);
    } catch { /* the code stays visible to copy by hand */ }
  }

  function connectBlock(computer: FriendComputer): string | null {
    if (inSession || $connection.preparing) return $t('Finish your current session before connecting to another computer');
    if (!computer.online) return $t('This computer is offline');
    if (runtime.capabilities.clientEngine.state !== 'available') return runtime.capabilities.clientEngine.reason ?? $t('Install the desktop app to connect');
    if (!$presence.online || !$presence.deviceId) return $presence.error ?? $t('This computer is not registered with the server yet');
    return null;
  }

  async function connect(computer: FriendComputer): Promise<void> {
    const requester = $presence.deviceId;
    const routeAddress = $presence.routeAddress;
    if (!requester || connectBlock(computer) || busyId) return;
    busyId = computer.id;
    error = null;
    try {
      const result = await session.startFriend(
        (client) => client.connectToFriend(computer.id, requester, $preferences.networkMode),
        // While on a friend's computer the app holds only that session's
        // token, so this computer stops hosting and sharing until it returns.
        async () => {
          await sharing.shutdown().catch(() => undefined);
          if ($host.online || $host.busy) await host.offline().catch(() => undefined);
        }
      );
      presence.startGuest(result.deviceId, routeAddress);
      connection.begin(result.session);
    } catch (caught) {
      if (mounted) error = message(caught, $t('Unable to request a connection'));
    } finally {
      if (mounted) busyId = null;
    }
  }

  onMount(() => {
    mounted = true;
    void load();
    const timer = window.setInterval(() => {
      if (document.visibilityState === 'visible' && !busyId) void load(true);
    }, 10_000);
    return () => { mounted = false; window.clearInterval(timer); };
  });
</script>

<section class="page friends-page">
  <header class="page-header">
    <div><h1>{$t('Friends')}</h1><p>{$t('Connect to computers of people you know, and share yours with them. Each connection still needs their OK.')}</p></div>
    <div class="button-row"><button class="button" onclick={() => load()} disabled={loading}><Icon name="refresh" />{$t('Refresh')}</button></div>
  </header>

  {#if error}<div class="notice error" role="alert">{$t(error)}</div>{/if}
  {#if notice}<div class="notice" role="status">{notice}</div>{/if}

  <div class="grid two">
    <article class="card card-body stack">
      <div><h2 class="card-title">{$t('Your friend code')}</h2><p class="card-subtitle">{$t('Give this code to a friend so they can add you. It shows nothing else about your account.')}</p></div>
      <div class="code-row">
        <strong class="friend-code" aria-label={$t('Your friend code')}>{friendCode || '····-····'}</strong>
        <button class="button small" disabled={!friendCode} onclick={copyCode}>{copied ? $t('Copied') : $t('Copy')}</button>
        <button class="button small ghost" disabled={busyId !== null} onclick={() => { const client = session.client(); if (client && window.confirm($t('Make a new friend code? The old one stops working; your friends stay.'))) void act('code', () => client.newFriendCode()); }}>{$t('New code')}</button>
      </div>
    </article>
    <form class="card card-body stack" onsubmit={add}>
      <div><h2 class="card-title">{$t('Add a friend')}</h2><p class="card-subtitle">{$t('Enter the friend code they read to you.')}</p></div>
      <div class="code-row">
        <input class="input" bind:value={code} maxlength="12" autocomplete="off" spellcheck="false" placeholder="ABCD-2345" aria-label={$t('Friend code')} />
        <button class="button primary" type="submit" disabled={!canAdd || busyId !== null}>{busyId === 'add' ? $t('Sending…') : $t('Send request')}</button>
      </div>
    </form>
  </div>

  {#if loading && friends.length === 0}
    <div class="grid two"><div class="skeleton"></div><div class="skeleton"></div></div>
  {:else if friends.length === 0}
    <div class="card empty"><div><div class="empty-mark"><Icon name="friends" /></div><h2>{$t('No friends yet')}</h2><p>{$t('Add someone with their friend code. Once they accept, each of you chooses which computers the other may use.')}</p></div></div>
  {:else}
    <div class="stack">
      {#each sorted as friend (friend.id)}
        <article class="card card-body stack friend-card">
          <div class="friend-head">
            <span class="account-avatar" aria-hidden="true">{friend.name.slice(0, 1).toUpperCase()}</span>
            <div class="friend-name"><h2 class="card-title">{friend.name}</h2>
              <p class="card-subtitle">{friend.state === 'accepted' ? $t('Friend') : friend.state === 'incoming' ? $t('Wants to be your friend') : $t('Waiting for them to accept')}</p></div>
            <span class="button-row">
              {#if friend.state === 'incoming'}
                <button class="button small primary" disabled={busyId !== null} onclick={() => { const client = session.client(); if (client) void act(friend.id, () => client.acceptFriend(friend.id)); }}>{$t('Accept')}</button>
                <button class="button small" disabled={busyId !== null} onclick={() => remove(friend)}>{$t('Decline')}</button>
              {:else if friend.state === 'outgoing'}
                <button class="button small" disabled={busyId !== null} onclick={() => remove(friend)}>{$t('Cancel request')}</button>
              {:else}
                <button class="button small ghost danger-text" disabled={busyId !== null} onclick={() => remove(friend)}>{$t('Remove friend')}</button>
              {/if}
            </span>
          </div>

          {#if friend.state === 'accepted'}
            <div class="friend-columns">
              <div class="stack">
                <h3>{$t('Their computers')}</h3>
                {#if (theirComputers[friend.id] ?? []).length === 0}
                  <p class="muted">{$t('{name} has not shared a computer with you yet.', { name: friend.name })}</p>
                {:else}
                  <div class="security-list">
                    {#each theirComputers[friend.id] ?? [] as computer (computer.id)}
                      {@const block = connectBlock(computer)}
                      <div>
                        <span><strong>{computer.name}</strong><span>{computer.allowControl ? $t('View and control') : $t('View only')}{computer.sharedRegion ? ` · ${$t('Shared region: {summary}', { summary: regionSummary(computer.sharedRegion) })}` : ''}</span></span>
                        <span class="button-row">
                          <StatusPill state={computer.online ? 'online' : 'offline'} label={computer.online ? $t('Online') : $t('Offline')} />
                          <button class="button small primary" title={block ? $t(block) : undefined} disabled={block !== null || busyId !== null} onclick={() => connect(computer)}>{busyId === computer.id ? $t('Connecting…') : $t('Connect')}</button>
                        </span>
                      </div>
                    {/each}
                  </div>
                {/if}
              </div>
              <div class="stack">
                <h3>{$t('Your computers they may use')}</h3>
                {#if myComputers.length === 0}
                  <p class="muted">{$t('Turn on Host on a computer to be able to share it.')}</p>
                {:else}
                  <div class="security-list">
                    {#each myComputers as device (device.id)}
                      {@const level = shareLevel(friend, device.id)}
                      {@const region = sharedRegion(friend, device.id)}
                      <div>
                        <span>
                          <strong>{device.name}</strong>
                          {#if level !== 'none'}
                            <span>{region ? $t('Shared region: {summary}', { summary: regionSummary(region) }) : $t('Full screen')}</span>
                          {/if}
                        </span>
                        <span class="button-row">
                          {#if level !== 'none'}
                            <button type="button" class="button small" disabled={busyId !== null} onclick={() => { editingRegion = { friendId: friend.id, deviceId: device.id }; }}>{$t('Choose region')}</button>
                          {/if}
                          <select class="input share-select" aria-label={$t('Access for {name} on {computer}', { name: friend.name, computer: device.name })} value={level} disabled={busyId !== null} onchange={(event) => setLevel(friend, device, (event.currentTarget as HTMLSelectElement).value as ShareLevel)}>
                            {#each levels as option (option.value)}<option value={option.value}>{$t(option.label)}</option>{/each}
                          </select>
                        </span>
                      </div>
                    {/each}
                  </div>
                  <p class="muted small">{$t('You still accept every request on that computer. Lowering access ends their current connection.')}</p>
                {/if}
              </div>
            </div>
          {/if}
        </article>
      {/each}
    </div>
  {/if}

  {#if editingRegion}
    {@const activeFriend = friends.find((item) => item.id === editingRegion?.friendId)}
    {@const activeDevice = myComputers.find((item) => item.id === editingRegion?.deviceId)}
    {#if activeFriend && activeDevice}
      <FriendRegionModal
        friendName={activeFriend.name}
        computerName={activeDevice.name}
        isLocalComputer={isThisComputer(activeDevice)}
        initialRegion={sharedRegion(activeFriend, activeDevice.id)}
        saving={busyId === `${activeFriend.id}:${activeDevice.id}:region`}
        onsave={(next) => saveRegion(activeFriend, activeDevice, next)}
        onclose={() => { editingRegion = null; }}
      />
    {/if}
  {/if}
</section>

<style>
  .code-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .code-row .input { flex: 1; min-width: 160px; text-transform: uppercase; letter-spacing: 0.08em; }
  .friend-code { font-size: 24px; letter-spacing: 0.12em; font-variant-numeric: tabular-nums; margin-right: 8px; }
  .friend-head { display: flex; align-items: center; gap: 12px; }
  .friend-name { flex: 1; min-width: 0; }
  .friend-columns { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 20px; }
  .friend-columns h3 { margin: 0; font-size: 14px; }
  .share-select { width: auto; min-width: 150px; }
  .small { font-size: 13px; }
</style>
