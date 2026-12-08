import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/svelte';
import { afterEach, expect, it, vi } from 'vitest';
import type { Writable } from 'svelte/store';
const mocks = vi.hoisted(() => ({ snapshot: vi.fn() }));
vi.mock('../lib/collab', async (original) => ({
  ...(await original<typeof import('../lib/collab')>()),
  collabSnapshot: mocks.snapshot, collabPost: vi.fn(), openAnnotationOverlay: vi.fn(), closeAnnotationOverlay: vi.fn().mockResolvedValue(undefined)
}));
vi.mock('./GroupVoice.svelte', async () => ({ default: (await import('./testing/VoiceStub.svelte')).default }));
vi.mock('../stores/connection', async () => {
  const { writable } = await import('svelte/store');
  return { connection: writable({ session: null, engineRunning: false }) };
});
vi.mock('../stores/host', async () => {
  const { writable } = await import('svelte/store');
  return { host: writable({ deviceId: 'host', engineRunning: false, sharingActive: false, sessions: [] }) };
});
vi.mock('../stores/presence', async () => {
  const { writable } = await import('svelte/store');
  return { presence: writable({ deviceId: 'laptop' }) };
});
vi.mock('../stores/sharing', async () => {
  const { writable } = await import('svelte/store');
  return { sharing: writable({ ownGroup: null, paused: false, devices: [{ id: 'laptop', name: 'My Laptop' }], friendInvites: [] }) };
});
import { connection } from '../stores/connection';
import CommsDock from './CommsDock.svelte';
afterEach(cleanup);

const store = connection as unknown as Writable<Record<string, unknown>>;

it('stays in the corner and opens one panel with voice and chat during a session', async () => {
  mocks.snapshot.mockResolvedValue({ available: true, host: false, peers: 1, legacyPeers: 0, annotations: true, cursor: 0, events: [] });
  render(CommsDock);
  const idle = screen.getByRole('button', { name: /Chat & voice/ });
  expect(idle).toHaveClass('idle');
  await fireEvent.click(idle);
  expect(screen.getByText(/Chat and voice start when a session begins/)).toBeInTheDocument();
  await fireEvent.click(idle);

  store.set({ session: { id: 's1', status: 'accepted', sharingId: 'g1', wireProtocol: 'snv2' }, engineRunning: true });
  const toggle = screen.getByRole('button', { name: /Chat & voice/ });
  await waitFor(() => expect(toggle).not.toHaveClass('idle'));
  expect(toggle).toHaveAttribute('aria-expanded', 'false');
  expect(screen.getByTestId('voice-stub')).toHaveTextContent('client g1 s1');
  expect(document.getElementById('comms-panel')).toHaveAttribute('aria-hidden', 'true');

  await fireEvent.click(toggle);
  expect(toggle).toHaveAttribute('aria-expanded', 'true');
  expect(screen.getByRole('region', { name: 'Chat & voice' })).toHaveAttribute('aria-hidden', 'false');
  expect(screen.getByRole('textbox', { name: /Message/ })).toBeInTheDocument();

  store.set({ session: null, engineRunning: false });
  await waitFor(() => expect(toggle).toHaveClass('idle'));
  expect(screen.queryByTestId('voice-stub')).not.toBeInTheDocument();
});

it('counts unread messages on the closed button', async () => {
  mocks.snapshot.mockResolvedValue({ available: true, host: false, peers: 1, legacyPeers: 0, annotations: true, cursor: 1,
    events: [{ seq: 1, kind: 'chat', from: 'host', name: 'Office PC', own: false, text: 'hi', atMs: 0 }] });
  store.set({ session: { id: 's2', status: 'accepted', wireProtocol: 'snv2' }, engineRunning: true });
  render(CommsDock);
  expect(await screen.findByLabelText('1 unread messages')).toBeInTheDocument();
  await fireEvent.click(screen.getByRole('button', { name: /Chat & voice/ }));
  await waitFor(() => expect(screen.queryByLabelText('1 unread messages')).not.toBeInTheDocument());
});

it('shows a new message beside the closed button and opens the chat from it', async () => {
  mocks.snapshot.mockResolvedValue({ available: true, host: false, peers: 1, legacyPeers: 0, annotations: true, cursor: 1,
    events: [{ seq: 1, kind: 'chat', from: 'host', name: 'Office PC', own: false, text: 'Xem   giúp mình', atMs: 0 }] });
  store.set({ session: { id: 's3', status: 'accepted', wireProtocol: 'snv2' }, engineRunning: true });
  render(CommsDock);
  const bubble = await screen.findByRole('button', { name: /New message from Office PC/ });
  expect(bubble).toHaveTextContent('Xem giúp mình');
  await fireEvent.click(bubble);
  expect(screen.getByRole('button', { name: /Chat & voice/ })).toHaveAttribute('aria-expanded', 'true');
  await waitFor(() => expect(screen.queryByRole('button', { name: /New message from/ })).not.toBeInTheDocument());
});
