<script lang="ts">
  import { onMount } from 'svelte';
  import { t } from '../lib/i18n';
  import {
    MIN_REGION_SPAN,
    REGION_SCALE,
    SHARED_REGION_PRESETS,
    normalizeSharedRegion,
    regionSummary
  } from '../lib/friends';
  import { examCaptureScreen, listOpenWindows } from '../lib/platform';
  import type { OpenWindowRegion, SharedRegion } from '../lib/types';

  let {
    friendName,
    computerName,
    isLocalComputer = false,
    initialRegion,
    saving = false,
    onsave,
    onclose
  }: {
    friendName: string;
    computerName: string;
    isLocalComputer?: boolean;
    initialRegion: SharedRegion | null;
    saving?: boolean;
    onsave: (region: SharedRegion | null) => void;
    onclose: () => void;
  } = $props();

  let draft = $state<SharedRegion | null>(null);
  let label = $state('');
  let preview = $state<string | null>(null);
  let windows = $state<OpenWindowRegion[]>([]);
  let canvasEl = $state<HTMLDivElement>();
  let dragStart = $state<{ x: number; y: number } | null>(null);

  $effect(() => {
    const clean = normalizeSharedRegion(initialRegion);
    draft = clean;
    label = clean?.label ?? '';
  });

  function pointerToRegion(clientX: number, clientY: number): { x: number; y: number } {
    if (!canvasEl) return { x: 0, y: 0 };
    const rect = canvasEl.getBoundingClientRect();
    const rx = Math.max(0, Math.min(1, (clientX - rect.left) / Math.max(1, rect.width)));
    const ry = Math.max(0, Math.min(1, (clientY - rect.top) / Math.max(1, rect.height)));
    return { x: Math.round(rx * REGION_SCALE), y: Math.round(ry * REGION_SCALE) };
  }

  function beginDrag(event: PointerEvent): void {
    if (event.button !== 0 || !canvasEl) return;
    canvasEl.setPointerCapture(event.pointerId);
    const point = pointerToRegion(event.clientX, event.clientY);
    dragStart = point;
    draft = normalizeSharedRegion({
      x: point.x,
      y: point.y,
      width: MIN_REGION_SPAN,
      height: MIN_REGION_SPAN,
      label: label.trim() || undefined
    });
  }

  function moveDrag(event: PointerEvent): void {
    if (!dragStart) return;
    const current = pointerToRegion(event.clientX, event.clientY);
    const left = Math.min(dragStart.x, current.x);
    const top = Math.min(dragStart.y, current.y);
    const width = Math.max(MIN_REGION_SPAN, Math.abs(current.x - dragStart.x));
    const height = Math.max(MIN_REGION_SPAN, Math.abs(current.y - dragStart.y));
    draft = normalizeSharedRegion({
      x: left,
      y: top,
      width,
      height,
      label: label.trim() || undefined
    });
  }

  function endDrag(event: PointerEvent): void {
    if (!dragStart) return;
    if (canvasEl?.hasPointerCapture(event.pointerId)) {
      canvasEl.releasePointerCapture(event.pointerId);
    }
    dragStart = null;
  }

  function pickPreset(presetRegion: SharedRegion | null, presetLabel: string): void {
    if (!presetRegion) {
      draft = null;
      label = '';
      return;
    }
    label = $t(presetLabel);
    draft = normalizeSharedRegion({ ...presetRegion, label });
  }

  function pickWindow(win: OpenWindowRegion): void {
    const winLabel = win.app && win.title !== win.app ? `${win.app} — ${win.title}` : win.title || win.app;
    label = winLabel.slice(0, 60);
    draft = normalizeSharedRegion({
      x: win.x,
      y: win.y,
      width: win.width,
      height: win.height,
      label
    });
  }

  function save(): void {
    if (!draft) {
      onsave(null);
      return;
    }
    onsave(normalizeSharedRegion({ ...draft, label: label.trim() || undefined }));
  }

  async function refreshLocalContext(): Promise<void> {
    if (!isLocalComputer) return;
    const [shot, openList] = await Promise.all([
      examCaptureScreen(false).catch(() => null),
      listOpenWindows().catch(() => [] as OpenWindowRegion[])
    ]);
    if (shot) preview = `data:image/jpeg;base64,${shot}`;
    windows = openList;
  }

  onMount(() => {
    void refreshLocalContext();
  });
</script>

<div class="region-backdrop" role="presentation" onclick={(event) => { if (event.target === event.currentTarget && !saving) onclose(); }}>
  <div class="card card-body stack region-dialog" role="dialog" aria-modal="true" aria-label={$t('Shared working region')}>
    <div class="dialog-head">
      <div>
        <h2 class="card-title">{$t('Shared working region')}</h2>
        <p class="card-subtitle">{$t('Choose one area on {computer} where you and {name} work together. Everything outside is hidden and locked.', { computer: computerName, name: friendName })}</p>
      </div>
      <button class="button small ghost" type="button" disabled={saving} onclick={onclose}>{$t('Close')}</button>
    </div>

    <div class="preset-row" role="group" aria-label={$t('Region presets')}>
      {#each SHARED_REGION_PRESETS as preset (preset.id)}
        {@const active = preset.region === null ? draft === null : draft !== null && draft.x === preset.region.x && draft.y === preset.region.y && draft.width === preset.region.width && draft.height === preset.region.height}
        <button type="button" class="button small" class:primary={active} onclick={() => pickPreset(preset.region, preset.labelKey)}>{$t(preset.labelKey)}</button>
      {/each}
    </div>

    {#if isLocalComputer && windows.length > 0}
      <div class="field">
        <label for="region-window-select">{$t('Or snap to an open window on this computer')}</label>
        <select
          id="region-window-select"
          class="input"
          onchange={(event) => {
            const idx = Number((event.currentTarget as HTMLSelectElement).value);
            const chosen = Number.isInteger(idx) && idx >= 0 ? windows[idx] : undefined;
            if (chosen) pickWindow(chosen);
            (event.currentTarget as HTMLSelectElement).value = '';
          }}
        >
          <option value="">{$t('Choose an open window…')}</option>
          {#each windows as win, index (index)}
            <option value={index}>{win.app ? `${win.app} — ${win.title}` : win.title}</option>
          {/each}
        </select>
      </div>
    {/if}

    <div
      bind:this={canvasEl}
      class="screen-canvas"
      role="application"
      aria-label={$t('Drag on the screen preview to select a shared region')}
      onpointerdown={beginDrag}
      onpointermove={moveDrag}
      onpointerup={endDrag}
      onpointercancel={endDrag}
    >
      {#if preview}
        <img src={preview} alt={$t('Preview of {computer}', { computer: computerName })} draggable="false" />
      {:else}
        <div class="screen-placeholder">
          <span>{$t('Drag here to draw the shared working region')}</span>
        </div>
      {/if}
      {#if draft}
        <div class="mask-overlay"></div>
        <div
          class="active-box"
          style={`left:${draft.x / 100}%;top:${draft.y / 100}%;width:${draft.width / 100}%;height:${draft.height / 100}%;`}
        >
          <span>{regionSummary({ ...draft, label: label.trim() || undefined })}</span>
        </div>
      {:else}
        <div class="full-badge">{$t('Full screen')}</div>
      {/if}
    </div>

    {#if draft}
      <div class="field">
        <label for="region-label">{$t('Region name (optional)')}</label>
        <input id="region-label" class="input" maxlength="60" bind:value={label} placeholder={$t('For example: Code editor, Figma, Browser')} />
      </div>
    {/if}

    <div class="dialog-foot">
      <small class="muted">
        {#if draft}
          {$t('Selected region: {summary}', { summary: regionSummary({ ...draft, label: label.trim() || undefined }) })}
        {:else}
          {$t('Both computers can see and use the whole screen.')}
        {/if}
      </small>
      <span class="button-row">
        {#if draft}
          <button type="button" class="button" disabled={saving} onclick={() => { draft = null; label = ''; }}>{$t('Use full screen')}</button>
        {/if}
        <button type="button" class="button primary" disabled={saving} onclick={save}>{saving ? $t('Saving…') : $t('Save region')}</button>
      </span>
    </div>
  </div>
</div>

<style>
  .region-backdrop {
    position: fixed;
    inset: 0;
    z-index: 60;
    background: rgba(6, 8, 14, 0.72);
    backdrop-filter: blur(6px);
    display: grid;
    place-items: center;
    padding: 20px;
  }
  .region-dialog {
    width: min(680px, 100%);
    max-height: 90vh;
    overflow: auto;
  }
  .dialog-head, .dialog-foot {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    flex-wrap: wrap;
  }
  .preset-row {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
  }
  .screen-canvas {
    position: relative;
    width: 100%;
    aspect-ratio: 16 / 10;
    border-radius: 12px;
    overflow: hidden;
    border: 1px solid var(--border);
    background: radial-gradient(circle at 30% 20%, rgba(88, 118, 255, 0.18), rgba(15, 18, 28, 0.95));
    cursor: crosshair;
    user-select: none;
    touch-action: none;
  }
  .screen-canvas img {
    width: 100%;
    height: 100%;
    object-fit: fill;
    display: block;
    pointer-events: none;
  }
  .screen-placeholder {
    position: absolute;
    inset: 0;
    display: grid;
    place-items: center;
    color: var(--muted);
    font-size: 13px;
    background-image:
      linear-gradient(to right, rgba(255, 255, 255, 0.05) 1px, transparent 1px),
      linear-gradient(to bottom, rgba(255, 255, 255, 0.05) 1px, transparent 1px);
    background-size: 10% 10%;
    pointer-events: none;
  }
  .mask-overlay {
    position: absolute;
    inset: 0;
    background: rgba(5, 7, 12, 0.62);
    pointer-events: none;
  }
  .active-box {
    position: absolute;
    border: 2px solid var(--accent, #7aa2ff);
    box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.28), inset 0 0 0 9999px rgba(122, 162, 255, 0.14);
    border-radius: 6px;
    display: flex;
    align-items: flex-start;
    justify-content: flex-start;
    padding: 6px 8px;
    pointer-events: none;
  }
  .active-box span, .full-badge {
    background: rgba(12, 15, 24, 0.86);
    color: #fff;
    font-size: 12px;
    padding: 2px 8px;
    border-radius: 999px;
    max-width: 100%;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .full-badge {
    position: absolute;
    top: 10px;
    left: 10px;
    pointer-events: none;
  }
</style>
