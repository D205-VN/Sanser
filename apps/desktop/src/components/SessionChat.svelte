<script lang="ts">
  import { t, intlLocale } from '../lib/i18n';
  import { onMount, untrack } from 'svelte';
  import Icon from './Icon.svelte';
  import { createCollab, type ChatMessage } from '../stores/collab';
  import { collabPost, collabSnapshot, setGroupAnnotations, utf8Bytes, CHAT_BYTES, validChat, type CollabKind } from '../lib/collab';
  import { showChatAlert } from '../lib/connectionAlerts';

  let { kind, sessionId, selfName = '', names = {}, active = false, onunread, onmessage }: { kind: CollabKind; sessionId?: string; selfName?: string; names?: Record<string, string>; active?: boolean; onunread?: (count: number) => void; onmessage?: (message: { name: string; text: string }) => void } = $props();

  // Messages from one sender within this window share a single header, like Discord.
  const GROUP_MS = 5 * 60_000;
  const AVATAR_COLORS = ['#5865f2', '#3ba55d', '#faa61a', '#ed4245', '#eb459e', '#1abc9c', '#9b59b6', '#e67e22'];

  let alive = false;
  const collab = createCollab({
    snapshot: collabSnapshot,
    post: collabPost,
    incoming: (message) => {
      onmessage?.({ name: display(message), text: message.text });
      if (typeof document === 'undefined' || document.hasFocus()) return;
      void showChatAlert(display(message), message.text, $t('Sanser · New message'), () => alive).catch(() => undefined);
    }
  });
  let draft = $state('');
  let composing = $state(false);
  let legacySince = $state<number | null>(null);
  let now = $state(Date.now());
  let list = $state<HTMLElement | null>(null);
  let box = $state<HTMLTextAreaElement | null>(null);
  let annotationsOff = false;

  $effect(() => {
    const scope = { kind, sessionId };
    untrack(() => { collab.attach(scope); void collab.refresh(); });
  });
  onMount(() => {
    alive = true;
    const timer = window.setInterval(() => { now = Date.now(); void collab.refresh(); }, 250);
    const focus = () => collab.setReading(active && document.hasFocus());
    window.addEventListener('focus', focus); window.addEventListener('blur', focus);
    return () => {
      alive = false; window.clearInterval(timer);
      window.removeEventListener('focus', focus); window.removeEventListener('blur', focus);
      collab.detach();
    };
  });
  // Messages count as read while the Chat & voice corner is open.
  $effect(() => { collab.setReading(active && (typeof document === 'undefined' || document.hasFocus())); });
  $effect(() => { onunread?.($collab.unread); });

  // Older peers: wait a few seconds for capability negotiation before warning.
  const waitingForPeers = $derived($collab.live && $collab.available && $collab.peers === 0 && $collab.legacyPeers > 0);
  $effect(() => { if (waitingForPeers) { if (legacySince === null) legacySince = Date.now(); } else legacySince = null; });
  const legacy = $derived(legacySince !== null && now - legacySince > 4000);
  const ready = $derived($collab.live && $collab.available && $collab.peers > 0);
  const bytes = $derived(utf8Bytes(draft));

  // Drawing on screen is gone from the app. A host still turns it off for the group so
  // viewers on older versions cannot draw over the shared screen either.
  $effect(() => {
    if (kind !== 'host' || !ready || !$collab.annotations || annotationsOff) return;
    annotationsOff = true;
    void setGroupAnnotations(false).catch(() => { annotationsOff = false; });
  });
  $effect(() => {
    const count = $collab.messages.length;
    const element = list;
    if (count && element) untrack(() => queueMicrotask(() => { element.scrollTop = element.scrollHeight; }));
  });

  const rows = $derived($collab.messages.map((item, index) => {
    const previous = $collab.messages[index - 1];
    const first = !previous || sender(previous) !== sender(item) || item.atMs - previous.atMs > GROUP_MS;
    return { item, first };
  }));

  function sender(item: ChatMessage): string {
    return item.own ? 'self' : `${item.from}:${item.name}`;
  }
  function display(item: ChatMessage): string {
    if (item.own) return selfName || $t('You');
    if (kind === 'host') return names[item.from] || item.name || $t('Viewer');
    if (item.from === 'host' || item.from === '-') return item.name ? $t('{name} (host)', { name: item.name }) : $t('Host');
    return item.name || $t('Viewer');
  }
  function initial(name: string): string {
    return (name.trim()[0] ?? '?').toUpperCase();
  }
  function colour(key: string): string {
    let hash = 0;
    for (const char of key) hash = (hash * 31 + char.charCodeAt(0)) | 0;
    return AVATAR_COLORS[Math.abs(hash) % AVATAR_COLORS.length] ?? '#5865f2';
  }
  function time(at: number): string {
    return new Date(at).toLocaleTimeString($intlLocale, { hour: '2-digit', minute: '2-digit' });
  }
  function resize(): void {
    if (!box) return;
    box.style.height = 'auto';
    box.style.height = `${Math.min(box.scrollHeight, 120)}px`;
  }
  async function send(): Promise<void> {
    if (composing || !validChat(draft) || !ready) return;
    const text = draft;
    if (await collab.send(text, selfName)) { draft = draft === text ? '' : draft; queueMicrotask(resize); }
  }
  function keydown(event: KeyboardEvent): void {
    if (event.key === 'Enter' && !event.shiftKey && !composing && !event.isComposing) { event.preventDefault(); void send(); }
  }
</script>

<section class="session-chat" aria-label={$t('Chat')}>
  <div class="chat-heading"><Icon name="chat" /><strong>{$t('Chat')}</strong>
    <span class="chat-status" class:live={ready}>{ready ? (kind === 'host' ? $t('{count} connected', { count: $collab.peers }) : $t('Available')) : legacy ? $t('Update needed') : $t('Waiting for the other computer')}</span>
  </div>
  {#if $collab.live && !$collab.available}
    <p class="notice" role="status">{$t('Update Sanser on this computer to use chat. The session continues normally.')}</p>
  {:else if legacy}
    <p class="notice" role="status">{$t('The other computer needs to update Sanser to use chat. The session continues normally.')}</p>
  {:else}
    {#if ready && $collab.legacyPeers > 0 && kind === 'host'}<p class="muted note">{$t('Some viewers use an older Sanser and will not see chat until they update.')}</p>{/if}
    <div class="messages" role="log" aria-live="polite" aria-label={$t('Chat messages')} bind:this={list}>
      {#each rows as { item, first } (item.seq)}
        {#if first}
          <div class="message first">
            <span class="avatar" aria-hidden="true" style={`--avatar:${colour(sender(item))}`}>{initial(display(item))}</span>
            <div class="content">
              <div class="meta"><strong>{display(item)}</strong><time>{time(item.atMs)}</time></div>
              <p>{item.text}</p>
            </div>
          </div>
        {:else}
          <div class="message">
            <time class="gutter" aria-hidden="true">{time(item.atMs)}</time>
            <div class="content"><p>{item.text}</p></div>
          </div>
        {/if}
      {:else}
        <p class="empty">{ready ? $t('No messages yet. Messages disappear when the session ends.') : $t('Chat starts when the other computer connects.')}</p>
      {/each}
    </div>
    <div class="composer" class:disabled={!ready}>
      <textarea class="chat-input" bind:this={box} id={`chat-${kind}`} rows="1" bind:value={draft} autocomplete="off" disabled={!ready || $collab.sending}
        aria-label={$t('Message')} placeholder={$t('Message…')}
        oninput={resize}
        oncompositionstart={() => { composing = true; }} oncompositionend={(event) => { draft = event.currentTarget.value; composing = false; }}
        onkeydown={keydown}></textarea>
      <button class="send" aria-label={$t('Send')} title={$t('Send')} disabled={!ready || composing || $collab.sending || !validChat(draft)} onclick={send}><Icon name="arrow" /></button>
    </div>
    {#if bytes > CHAT_BYTES * 0.8}<p class="limit" class:over={bytes > CHAT_BYTES}>{$t('{used}/{max} bytes · plain text only', { used: bytes, max: CHAT_BYTES })}</p>{/if}
    {#if $collab.error}<p class="notice error" role="alert">{$t($collab.error)}</p>{/if}
  {/if}
</section>

<style>
  .session-chat { display: grid; gap: 8px; }
  .chat-heading { display: flex; align-items: center; gap: 8px; padding: 0 2px; }
  .chat-heading :global(svg) { width: 17px; height: 17px; color: var(--accent); }
  .chat-status { margin-left: auto; color: var(--muted); font-size: 12.5px; }
  .chat-status.live::before { content: ''; display: inline-block; width: 7px; height: 7px; margin-right: 6px; border-radius: 50%; background: #3ba55d; vertical-align: 1px; }
  .note { margin: 0; font-size: 12.5px; }
  .messages { max-height: 300px; min-height: 96px; overflow-y: auto; display: flex; flex-direction: column; padding: 6px 0; border-radius: 14px; background: var(--layer-option, var(--sn-background)); }
  .message { display: grid; grid-template-columns: 52px 1fr; align-items: start; padding: 1px 12px 1px 0; }
  .message.first { margin-top: 10px; padding-top: 2px; }
  .message.first:first-child { margin-top: 2px; }
  .message:hover { background: color-mix(in srgb, var(--text, #fff) 4%, transparent); }
  .avatar { justify-self: center; width: 32px; height: 32px; margin-top: 2px; border-radius: 50%; display: grid; place-items: center; background: var(--avatar); color: #fff; font-size: 14px; font-weight: 600; }
  .content { min-width: 0; }
  .meta { display: flex; align-items: baseline; gap: 8px; }
  .meta strong { font-size: 14px; font-weight: 600; color: var(--text); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .meta time { color: var(--muted); font-size: 11.5px; flex-shrink: 0; }
  .gutter { justify-self: center; padding-top: 3px; color: var(--muted); font-size: 10.5px; visibility: hidden; }
  .message:hover .gutter { visibility: visible; }
  .content p { margin: 0; font-size: 14px; line-height: 1.4; white-space: pre-wrap; overflow-wrap: anywhere; color: color-mix(in srgb, var(--text, #fff) 88%, transparent); }
  .empty { margin: auto 16px; color: var(--muted); font-size: 13px; text-align: center; }
  .composer { display: flex; align-items: flex-end; gap: 6px; padding: 6px 6px 6px 14px; border-radius: 12px; background: var(--layer-option, var(--sn-background)); border: 1px solid transparent; }
  .composer:focus-within { border-color: color-mix(in srgb, var(--accent) 45%, transparent); }
  .composer.disabled { opacity: .6; }
  .composer .chat-input { flex: 1; min-height: 22px; max-height: 120px; padding: 6px 0; border: 0; outline: 0; resize: none; background: transparent; color: var(--text); font: inherit; font-size: 14px; line-height: 1.4; }
  .composer .chat-input::placeholder { color: var(--muted); }
  .send { display: grid; place-items: center; width: 32px; height: 32px; border: 0; border-radius: 8px; background: var(--accent); color: #fff; cursor: pointer; flex-shrink: 0; }
  .send:disabled { background: transparent; color: var(--muted); cursor: default; }
  .send :global(svg) { width: 16px; height: 16px; }
  .limit { margin: 0 4px; color: var(--muted); font-size: 12px; }
  .over { color: var(--red, #d33); }
</style>
