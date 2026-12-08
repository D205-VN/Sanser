<script lang="ts">
  import { t } from '../lib/i18n';
  import { onDestroy, onMount } from 'svelte';
  import Icon from './Icon.svelte';
  import type { ConnectionSession } from '../lib/types';
  import { hostConnectionAlerts, type HostConnectionAlert } from '../lib/connectionAlerts';
  import { connectionAlerts } from '../stores/connectionAlerts';
  import { host } from '../stores/host';
  import { sharing } from '../stores/sharing';
  import { session } from '../stores/session';
  let stopping = $state<string | null>(null);
  let error = $state<string | null>(null);
  $effect(() => {
    const owner = $session.mode === 'cloud' ? $session.account?.id ?? null : null;
    connectionAlerts.observe(owner, hostConnectionAlerts($host.engineRunning, $host.sessions,
      $sharing.ownGroup, $sharing.paused, $sharing.peerVideo, $sharing.devices));
  });
  onMount(() => { void connectionAlerts.checkPermission(); });
  onDestroy(() => connectionAlerts.observe(null, []));
  async function stop(alert: HostConnectionAlert): Promise<void> {
    stopping = alert.id; error = null;
    try {
      if (alert.sharingId) {
        const member = $sharing.ownGroup?.id === alert.sharingId ? $sharing.ownGroup.members.find((item) => item.id === alert.memberId && item.sessionId === alert.sessionId) : null;
        if (member) await sharing.remove(member);
      } else if (($host.sessions as ConnectionSession[]).some((item) => item.id === alert.sessionId && item.status === 'accepted')) await host.disconnect(alert.sessionId);
    } catch (value) { error = value instanceof Error ? value.message : $t('Unable to stop access'); }
    finally { stopping = null; }
  }
</script>

{#if $connectionAlerts.items.length}
  <aside class="connection-alerts" aria-label={$t('Incoming computer connections')} aria-live="polite">
    {#each $connectionAlerts.items as alert (alert.id)}
      <article class="connection-alert">
        <div class="alert-icon"><Icon name="monitor" /></div>
        <div class="alert-content"><strong>{alert.deviceName}</strong><p>{alert.sharingId ? $t('Joined your screen sharing') : $t('Remote connection approved')} · {alert.viewOnly ? $t('View only') : $t('Mouse & keyboard access')}</p>
          <button class="stop-access" disabled={stopping !== null} onclick={() => stop(alert)}>{stopping === alert.id ? $t('Stopping…') : alert.viewOnly ? $t('Stop viewing') : $t('Stop access')}</button>
          {#if $connectionAlerts.permission === 'not-granted' || $connectionAlerts.permission === 'unknown'}<button class="enable-alerts" onclick={() => connectionAlerts.checkPermission(true)}>{$t('Enable desktop alerts')}</button>{/if}
        </div>
        <button class="dismiss-alert" aria-label={$t('Dismiss connection alert for {name}', { name: alert.deviceName })} title={$t('Dismiss notification')} onclick={() => connectionAlerts.dismiss(alert.id)}>×</button>
      </article>
    {/each}
    {#if error}<p class="alert-error" role="alert">{$t(error)}</p>{/if}
  </aside>
{/if}

<style>
  .connection-alerts { --alert-red: #ff9ca5; position: fixed; right: 24px; top: 108px; z-index: 80; width: min(380px, calc(100vw - 32px)); display: grid; gap: 10px; }
  .connection-alert { display: flex; align-items: flex-start; gap: 12px; padding: 18px; background: var(--glass-strong, var(--surface, #19212e)); border: 1px solid var(--glass-border, var(--border, #334257)); border-radius: 22px; box-shadow: var(--glass-shadow, 0 16px 48px #0005); backdrop-filter: blur(22px) saturate(1.3); -webkit-backdrop-filter: blur(22px) saturate(1.3); }
  .alert-icon { width: 36px; height: 36px; flex-shrink: 0; padding: 8px; color: var(--accent); background: #61d4b51a; border-radius: 10px; }
  .alert-content { min-width: 0; flex: 1; } strong { display: block; overflow-wrap: anywhere; font-size: 14px; }
  p { margin: 5px 0 12px; font-size: 13px; color: var(--muted); line-height: 1.6; }
  button { cursor: pointer; font: inherit; } .stop-access, .enable-alerts { border: 0; background: none; padding: 0; font-size: 13px; }
  .stop-access { color: var(--alert-red); font-weight: 600; } .enable-alerts { color: var(--accent); margin-left: 12px; }
  .dismiss-alert { border: 0; color: var(--muted); background: none; padding: 0 3px; font-size: 22px; line-height: 20px; }
  .alert-error { padding: 12px; background: var(--surface); border-radius: 10px; color: var(--alert-red); }
  /* The pale red is for dark glass; light mode needs a deeper red to stay readable. */
  :global(:root[data-theme='light']) .connection-alerts { --alert-red: #c4283a; }
  @media (max-width: 640px) { .connection-alerts { top: 16px; right: 16px; } }
</style>
