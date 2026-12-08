<script lang="ts">
  import { t } from '../lib/i18n';
  import Icon from './Icon.svelte';
  import GroupVoice from './GroupVoice.svelte';
  import SessionChat from './SessionChat.svelte';
  import { connection } from '../stores/connection';
  // `$host` is also a Svelte 5 rune name, so ESLint would not see a `$host` store read.
  import { host as hostStore } from '../stores/host';
  import { presence } from '../stores/presence';
  import { sharing } from '../stores/sharing';
  import type { ConnectionSession } from '../lib/types';

  // Chat and group voice for whatever this computer is in right now, in one
  // corner panel instead of cards on separate pages. The pieces stay mounted
  // while the panel is closed so voice, unread counts and alerts keep working.
  let open = $state(false);
  let unread = $state(0);
  let voiceState = $state({ joined: false, capture: false });
  // The newest message from someone else, shown briefly beside the button
  // while the panel is closed. Click it to open the conversation.
  let preview = $state<{ id: number; name: string; text: string } | null>(null);
  let previewTimer: ReturnType<typeof setTimeout> | undefined;
  let previewId = 0;
  const PREVIEW_MS = 6_000;
  function showPreview(message: { name: string; text: string }): void {
    if (open) return;
    clearTimeout(previewTimer);
    preview = { id: ++previewId, name: message.name, text: message.text.replace(/\s+/g, ' ').trim() };
    previewTimer = setTimeout(() => { preview = null; }, PREVIEW_MS);
  }
  function hidePreview(): void { clearTimeout(previewTimer); preview = null; }
  $effect(() => { if (open) hidePreview(); });
  $effect(() => () => clearTimeout(previewTimer));

  function deviceName(id: string | null | undefined): string {
    return (id && $sharing.devices.find((device) => device.id === id)?.name) || '';
  }
  // Viewer side: a remote session this computer opened.
  const client = $derived.by(() => {
    const state = $connection.session;
    if (!state || state.status !== 'accepted' || !$connection.engineRunning) return null;
    return { id: state.id, sharingId: state.sharingId ?? null, chat: state.wireProtocol === 'snv2' };
  });
  // Host side: one viewer connected directly, outside a sharing group.
  const hostSession: ConnectionSession | null = $derived(
    $hostStore.engineRunning && !$hostStore.sharingActive ? ($hostStore.sessions.find((item) => item.status === 'accepted') ?? null) : null
  );
  // Host side: this computer's sharing group with several viewers.
  const group = $derived($sharing.ownGroup);
  const groupNames = $derived(Object.fromEntries((group?.members ?? [])
    .filter((member) => member.state === 'invited' || member.state === 'accepted')
    .map((member) => {
      const friend = $sharing.friendInvites.find((invite) => invite.memberId === member.id);
      return [member.id, friend ? $t('{name} (friend)', { name: friend.name }) : deviceName(member.viewerDeviceId) || $t('Computer {id}', { id: member.viewerDeviceId.slice(0, 8) })];
    })));

  const available = $derived(client !== null || hostSession !== null || group !== null);
  $effect(() => { if (!available) { unread = 0; voiceState = { joined: false, capture: false }; hidePreview(); } });
  function keydown(event: KeyboardEvent): void { if (event.key === 'Escape' && open) open = false; }
</script>

<svelte:window onkeydown={keydown} />

<button class="comms-toggle" class:idle={!available} class:open aria-expanded={open} aria-controls="comms-panel" onclick={() => { open = !open; }}
    title={open ? $t('Hide chat and voice') : $t('Open chat and voice')}>
    <span class="comms-orb"><Icon name="chat" />{#if unread > 0 && !open}<span class="comms-badge" aria-label={$t('{count} unread messages', { count: unread })}>{unread > 99 ? '99+' : unread}</span>{/if}</span>
    <span class="comms-label"><strong>{$t('Chat & voice')}</strong>
      <small>{#if voiceState.joined}<span class="live-dot" class:talking={voiceState.capture}></span>{voiceState.capture ? $t('Microphone on') : $t('In voice')}{:else}{$t('Not in voice')}{/if}</small>
    </span>
  </button>

  {#if preview && !open}
    {#key preview.id}
      <button class="comms-preview" onclick={() => { open = true; }} aria-label={$t('New message from {name}. Open chat.', { name: preview.name })}>
        <strong>{preview.name}</strong><span>{preview.text}</span>
      </button>
    {/key}
  {/if}

  <section id="comms-panel" class="comms-panel" class:open aria-label={$t('Chat & voice')} aria-hidden={!open} inert={!open}>
    <header class="comms-header"><strong>{$t('Chat & voice')}</strong>
      <button class="comms-close" aria-label={$t('Hide chat and voice')} onclick={() => { open = false; }}><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" /></svg></button>
    </header>
    <div class="comms-body">
      {#if !available}
        <p class="comms-empty">{$t('Chat and voice start when a session begins: connect to a computer, or let one connect to this computer.')}</p>
      {:else if client}
        {#key client.id}
          {#if client.sharingId}<GroupVoice kind="client" sharingId={client.sharingId} sessionId={client.id} onstatus={(status) => { voiceState = status; }} />{/if}
          {#if !client.chat}<p class="comms-empty">{$t('Chat needs the newer connection type (SNV2) on both computers. This connection uses the older one, so chat is not available here.')}</p>{/if}
          {#if client.chat}<SessionChat kind="client" sessionId={client.id} selfName={deviceName($presence.deviceId)} embedded active={open} onunread={(count) => { unread = count; }} onmessage={showPreview} />{/if}
        {/key}
      {:else if group}
        {#key group.id}
          <GroupVoice kind="host" sharingId={group.id} onstatus={(status) => { voiceState = status; }} />
          {#if !$sharing.paused}<SessionChat kind="host" selfName={deviceName($hostStore.deviceId)} names={groupNames} embedded active={open} onunread={(count) => { unread = count; }} onmessage={showPreview} />{/if}
        {/key}
      {:else if hostSession}
        {#key hostSession.id}
          <SessionChat kind="host" names={{ '-': $t('Client {id}', { id: hostSession.requesterDeviceId.slice(0, 8) }) }} embedded active={open} onunread={(count) => { unread = count; }} onmessage={showPreview} />
        {/key}
      {/if}
    </div>
  </section>

<style>
  .comms-toggle {
    position: fixed; z-index: 26; right: 24px; bottom: 112px; display: flex; align-items: center; gap: 10px;
    height: 54px; padding: 0 16px 0 8px; border-radius: 27px; border: 1px solid var(--glass-border, var(--border));
    color: var(--text); background: var(--glass-strong, var(--surface)); box-shadow: var(--glass-shadow, 0 14px 36px -18px rgba(0, 0, 0, .5));
    backdrop-filter: blur(22px) saturate(1.3); -webkit-backdrop-filter: blur(22px) saturate(1.3);
    cursor: pointer; font: inherit; text-align: left; transition: transform .3s cubic-bezier(.3, 1.5, .5, 1);
  }
  .comms-toggle:active { transform: scale(.95); }
  /* No session: just the round button, so it stays findable without taking space. */
  .comms-toggle.idle { padding: 0 7px; }
  .comms-toggle.idle .comms-label { display: none; }
  .comms-toggle.idle .comms-orb { opacity: .85; }
  .comms-empty { margin: 4px 6px 10px; color: var(--muted); font-size: 13px; line-height: 1.6; }
  .comms-orb { position: relative; display: grid; place-items: center; width: 38px; height: 38px; border-radius: 50%; color: #fff;
    background: linear-gradient(135deg, var(--accent), #b59cff); box-shadow: inset 0 1px 0 rgba(255, 255, 255, .5); }
  .comms-orb :global(svg) { width: 18px; height: 18px; }
  .comms-badge { position: absolute; top: -4px; right: -4px; min-width: 18px; height: 18px; padding: 0 5px; border-radius: 9px; display: grid; place-items: center;
    font-size: 11px; font-weight: 700; color: #fff; background: var(--red, #e5484d); }
  .comms-label strong { display: block; font-size: 13px; }
  .comms-label small { display: flex; align-items: center; gap: 6px; color: var(--muted); font-size: 12px; }
  .live-dot { width: 7px; height: 7px; border-radius: 50%; background: var(--green); }
  .live-dot.talking { animation: comms-live 1.6s infinite; }
  @keyframes comms-live { 0% { box-shadow: 0 0 0 0 var(--green); } 70%, 100% { box-shadow: 0 0 0 7px transparent; } }

  .comms-panel {
    position: fixed; z-index: 27; right: 24px; bottom: 176px; width: min(380px, calc(100vw - 48px)); max-height: calc(100vh - 300px); min-height: 240px;
    display: flex; flex-direction: column; border-radius: 26px; border: 1px solid var(--glass-border, var(--border));
    background: var(--glass-strong, var(--surface)); box-shadow: var(--glass-shadow, 0 24px 60px -24px rgba(0, 0, 0, .6));
    backdrop-filter: blur(26px) saturate(1.3); -webkit-backdrop-filter: blur(26px) saturate(1.3);
    transform-origin: 90% 100%; transform: translateY(16px) scale(.92); opacity: 0; pointer-events: none; visibility: hidden;
    transition: transform .4s cubic-bezier(.3, 1.35, .45, 1), opacity .2s, visibility 0s .4s;
  }
  .comms-panel.open { transform: none; opacity: 1; pointer-events: auto; visibility: visible; transition: transform .4s cubic-bezier(.3, 1.35, .45, 1), opacity .2s; }
  .comms-header { display: flex; align-items: center; justify-content: space-between; padding: 14px 14px 6px 20px; font-size: 15px; }
  .comms-close { display: grid; place-items: center; width: 32px; height: 32px; border-radius: 50%; border: 0; color: var(--muted); background: transparent; cursor: pointer; }
  .comms-close:hover { color: var(--text); background: var(--layer-option, var(--surface)); }
  .comms-close svg { width: 16px; height: 16px; }
  .comms-body { overflow-y: auto; padding: 0 14px 14px; display: grid; gap: 12px; }
  .comms-body :global(.group-voice) { margin-top: 0; padding: 14px; border-radius: 18px; background: var(--layer-option, var(--sn-background)); }
  .comms-body :global(.messages) { max-height: 260px; }
  .comms-preview {
    position: fixed; z-index: 26; right: 24px; bottom: 176px; width: min(320px, calc(100vw - 48px)); display: grid; gap: 3px; padding: 12px 16px;
    border-radius: 20px 20px 6px 20px; border: 1px solid var(--glass-border, var(--border)); color: var(--text); text-align: left; font: inherit; cursor: pointer;
    background: var(--glass-strong, var(--surface)); box-shadow: var(--glass-shadow, 0 18px 40px -20px rgba(0, 0, 0, .55));
    backdrop-filter: blur(22px) saturate(1.3); -webkit-backdrop-filter: blur(22px) saturate(1.3);
    transform-origin: 95% 100%; animation: comms-preview-in .35s cubic-bezier(.3, 1.35, .45, 1);
  }
  .comms-preview strong { font-size: 12.5px; color: var(--accent); }
  .comms-preview span { font-size: 13.5px; line-height: 1.45; display: -webkit-box; -webkit-line-clamp: 3; line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; overflow-wrap: anywhere; }
  @keyframes comms-preview-in { from { opacity: 0; transform: translateY(10px) scale(.94); } }
  @media (prefers-reduced-motion: reduce) { .comms-panel, .comms-toggle { transition: none; } .comms-preview { animation: none; } }
</style>
