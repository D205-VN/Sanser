import { cleanup, fireEvent, render, screen } from '@testing-library/svelte';
import { afterEach, expect, it, vi } from 'vitest';
import { get } from 'svelte/store';

vi.mock('../lib/platform', async (original) => ({ ...(await original<typeof import('../lib/platform')>()), isTauriRuntime: () => false, saveNativePreferences: () => Promise.resolve(), loadNativePreferences: () => Promise.resolve(null), loginItemStatus: () => Promise.resolve({ supported: false, enabled: false }) }));

vi.mock('../stores/session', async (original) => ({ ...(await original<typeof import('../stores/session')>()) }));
import Settings from './Settings.svelte';
import { DEFAULT_PREFERENCES, preferences } from '../stores/preferences';
import type { RuntimeStatus } from '../lib/types';

afterEach(cleanup);

it('shows the values the chosen quality really uses and edits Custom from them', async () => {
  await preferences.save({ ...DEFAULT_PREFERENCES, stream: { ...DEFAULT_PREFERENCES.stream, profile: 'quality', resolution: '1080p', fps: 30, bitrateMbps: 9 } });
  render(Settings, { props: { runtime: { platform: 'macos-aarch64', capabilities: { clientCodecs: ['h264'] } } as unknown as RuntimeStatus, onSignOut: () => Promise.resolve() } });
  await fireEvent.click(await screen.findByRole('button', { name: 'Video' }));
  expect(screen.getByText(/40 Mb\/s/)).toBeTruthy();
  expect((screen.getByLabelText('Resolution') as HTMLSelectElement).value).toBe('1440p');
  await fireEvent.change(screen.getByLabelText('Frame rate'), { target: { value: '120' } });
  await vi.waitFor(() => expect(get(preferences).stream).toMatchObject({ profile: 'custom', resolution: '1440p', fps: 120, bitrateMbps: 40 }));
});
