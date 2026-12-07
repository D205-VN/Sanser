<script lang="ts">
  import { t } from '../lib/i18n';
  import { setTheme, theme } from '../lib/theme';
</script>

<button type="button" class="theme-toggle" aria-label={$theme === 'dark' ? $t('Light appearance') : $t('Dark appearance')} title={$theme === 'dark' ? $t('Light appearance') : $t('Dark appearance')} onclick={() => setTheme($theme === 'dark' ? 'light' : 'dark')}>
  {#if $theme === 'dark'}
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>
  {:else}
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/></svg>
  {/if}
</button>

<style>
  .theme-toggle { display: grid; place-items: center; width: 32px; height: 32px; flex: 0 0 auto; border: 1px solid var(--border); border-radius: 50%; color: var(--text); background: var(--surface); cursor: pointer; }
  .theme-toggle:hover { background: var(--surface-hover); }
  svg { width: 15px; height: 15px; }
</style>
