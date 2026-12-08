<script lang="ts">
  import { t } from '../lib/i18n';
  import { get } from 'svelte/store';
  import Icon from './Icon.svelte';
  import { sharingViewerCandidates } from '../lib/sharingInvitations';
  import type { Friend, SharingMember } from '../lib/types';
  import { session } from '../stores/session';
  import { host } from '../stores/host';
  import { presence } from '../stores/presence';
  import { sharing } from '../stores/sharing';
  import { diagnostics } from '../stores/diagnostics';
  let selected = $state('');
  let selectedFriend = $state('');
  let friends = $state<Friend[]>([]);
  let actionError = $state<string | null>(null);
  // Sharing errors are not shown on the host page; they are kept in Diagnostics.
  let loggedSharingError: string | null = null;
  $effect(() => {
    const error = actionError ?? ($sharing.supported ? $sharing.error : null);
    if (error && error !== loggedSharingError) diagnostics.add({ level: 'warn', category: 'session', message: error });
    loggedSharingError = error;
  });
  const group = $derived($sharing.ownGroup);
  const active = $derived(group?.members.filter((member) => member.state === 'invited' || member.state === 'accepted') ?? []);
  const ownComputer = $derived($sharing.devices.find((device) => device.id === $host.deviceId)?.computerId);
  const candidates = $derived(sharingViewerCandidates($sharing.devices, [$presence.deviceId, $host.deviceId], ownComputer, active.map((member) => member.viewerDeviceId)));
  // Friends answer from their own account, so an invitation holds a place
  // until they join or it is withdrawn.
  const pendingFriends = $derived($sharing.friendInvites.filter((invite) => invite.state === 'invited'));
  const reserved = $derived(active.length + pendingFriends.length);
  const friendCandidates = $derived(friends.filter((friend) => friend.state === 'accepted' && !$sharing.friendInvites.some((invite) => invite.friendId === friend.id)));
  const groupOpen = $derived(group !== null);
  $effect(() => {
    if (!groupOpen) return;
    let stopped = false;
    const load = async () => {
      const client = session.client();
      if (!client) return;
      try { const overview = await client.friends(); if (!stopped) friends = overview.friends; } catch { /* the friend list is optional here */ }
    };
    void load();
    const timer = window.setInterval(() => { void load(); }, 30_000);
    return () => { stopped = true; window.clearInterval(timer); };
  });
  function name(id: string, memberId?: string): string {
    const friend = memberId ? $sharing.friendInvites.find((invite) => invite.memberId === memberId) : undefined;
    if (friend) return $t('{name} (friend)', { name: friend.name });
    return $sharing.devices.find((device) => device.id === id)?.name ?? $t('Computer {id}', { id: id.slice(0, 8) });
  }
  function viewerState(member: SharingMember): string {
    const error = $sharing.peerErrors[member.id];
    if (error) return error;
    if (member.state === 'invited' && $sharing.friendInvites.some((invite) => invite.memberId === member.id)) return $t('Invitation sent · waiting for approval');
    if (member.state === 'invited') return $sharing.devices.find((device) => device.id === member.viewerDeviceId)?.online ? $t('Invitation sent · waiting for approval') : $t('Invited computer is offline. Remove this invitation and select its online registration.');
    const status = $sharing.peerVideo[member.id];
    if (status && !status.running) return $t('Connection stopped · remove this viewer and invite it again.');
    if (status?.videoState === 'paused') return $t('Video paused · viewer is falling behind. Retrying automatically; other viewers continue.');
    if (status?.videoState === 'probing') return $t('Testing recovery · video resumes when delivery is stable.');
    return member.startedAt !== undefined && !$sharing.paused ? $t('Watching · view only') : $t('Connecting · waiting for the first frame');
  }
  async function run(operation: () => Promise<void>): Promise<void> {
    actionError = null;
    try { await operation(); }
    catch (error) { actionError = error instanceof Error ? error.message : $t('Unable to update sharing'); }
  }
  async function inviteFriend(): Promise<void> { if (!get(host).online) { actionError = $t('Go online before inviting another computer'); return; } if (selectedFriend) await run(async () => { await sharing.inviteFriend(selectedFriend); selectedFriend = ''; }); }
  async function invite(): Promise<void> { if (!get(host).online) { actionError = $t('Go online before inviting another computer'); return; } if (selected) await run(async () => { await sharing.invite(selected); selected = ''; }); }
</script>

<article class="card card-body stack sharing-panel">
  <div class="sharing-heading">
    <div class="panel-heading"><span class="panel-icon"><Icon name="computers" /></span><div><h2 class="card-title">{$t('Share with multiple computers')} <span class="view-only-label">{$t('View only')}</span></h2><p class="card-subtitle">{$t('Invite up to 3 computers to watch your screen. Sound follows your host audio setting; each viewer can mute independently.')}</p></div></div>
    {#if group}<button class="button small danger" disabled={$sharing.busy} onclick={() => run(() => sharing.stop())}><Icon name="stop" />{$t('Stop sharing')}</button>{/if}
  </div>
  {#if !$sharing.supported}
    <div class="notice">{$t($sharing.error ?? '') || $t('Checking sharing support…')} <button class="button small" onclick={() => run(() => sharing.refresh())}>{$t('Check again')}</button></div>
  {:else if !group}
    <div class="button-row"><button class="button primary" disabled={!$host.online || $sharing.busy || $host.engineRunning || $host.launchingSessionId !== null} onclick={() => run(() => sharing.create())}>{$t('Start sharing')}</button><span class="muted">{$host.online ? $t('Invite your own computers or your friends.') : $t('Go online first.')}</span></div>
  {:else}
    {#if $sharing.paused}<div class="notice">{$t('This sharing group is paused on this computer. Stop sharing and start a new group to resume.')}</div>{/if}
    <p class="sharing-count" role="status">{$t('{watching} watching · {reserved}/{max} places reserved', { watching: $sharing.paused ? 0 : active.filter((member) => member.startedAt !== undefined && member.state === 'accepted' && (!$sharing.peerVideo[member.id] || ($sharing.peerVideo[member.id]?.videoState === 'active' && $sharing.peerVideo[member.id]?.ready && $sharing.peerVideo[member.id]?.running))).length, reserved, max: group.maxViewers })}</p>
    {#each active as member (member.id)}
      <div class="viewer-row"><div><strong>{name(member.viewerDeviceId, member.id)}</strong><p role="status">{viewerState(member)}</p></div><button class="button small danger" disabled={$sharing.busy} onclick={() => run(() => sharing.remove(member))}>{$t('Remove')}</button></div>
    {/each}
    {#each pendingFriends as invite (invite.id)}
      <div class="viewer-row"><div><strong>{$t('{name} (friend)', { name: invite.name })}</strong><p role="status">{$t('Invitation sent · waiting for your friend to join')}</p></div><button class="button small" disabled={$sharing.busy} onclick={() => run(() => sharing.cancelFriend(invite.id))}>{$t('Withdraw')}</button></div>
    {/each}
    {#if reserved < group.maxViewers}
      <div class="invite-row">
        <label for="sharing-viewer">{$t('Invite a computer')}</label>
        <select class="select" id="sharing-viewer" bind:value={selected} disabled={$sharing.busy || candidates.length === 0}>
          <option value="">{$t('Choose a computer…')}</option>
          {#each candidates as device (device.id)}<option value={device.id}>{device.name} · {device.platform} · {(device.computerId ?? device.id).slice(0, 6).toUpperCase()}</option>{/each}
        </select>
        <button class="button primary" disabled={!selected || $sharing.busy} onclick={invite}>{$t('Invite')}</button>
      </div>
      {#if candidates.length === 0}<p class="muted">{$t('Open Sanser and sign in on the other computer. Only online viewers can receive a new invitation.')}</p>{/if}
      <div class="invite-row">
        <label for="sharing-friend">{$t('Invite a friend')}</label>
        <select class="select" id="sharing-friend" bind:value={selectedFriend} disabled={$sharing.busy || friendCandidates.length === 0}>
          <option value="">{friendCandidates.length === 0 ? $t('No friends to invite') : $t('Choose a friend…')}</option>
          {#each friendCandidates as friend (friend.id)}<option value={friend.id}>{friend.name}</option>{/each}
        </select>
        <button class="button primary" disabled={!selectedFriend || $sharing.busy} onclick={inviteFriend}>{$t('Invite')}</button>
      </div>
      <p class="muted">{$t('Your friend chooses which of their computers to watch on. They see only this screen, never your account.')}</p>
    {/if}
  {/if}
</article>

<style>
  .sharing-panel { margin: 0 0 24px; }
  .sharing-heading, .viewer-row { display: flex; align-items: center; justify-content: space-between; gap: 16px; }
  .viewer-row { padding: 14px 0; border-bottom: 1px solid var(--border); }
  .viewer-row p { margin: 5px 0 0; color: var(--muted); font-size: 14px; }
  .sharing-count { color: var(--accent); margin: 0; }
  .invite-row { display: flex; align-items: center; gap: 12px; flex-wrap: wrap; }
  .invite-row select { flex: 1; min-width: 200px; }
  @media (max-width: 700px) { .sharing-heading { align-items: flex-start; flex-direction: column; } }
</style>
