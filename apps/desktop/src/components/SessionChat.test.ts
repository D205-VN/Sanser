import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/svelte';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
const mocks = vi.hoisted(() => ({ snapshot: vi.fn(), post: vi.fn(), annotations: vi.fn(), open: vi.fn() }));
vi.mock('../lib/collab', async (original) => ({
  ...(await original<typeof import('../lib/collab')>()),
  collabSnapshot: mocks.snapshot, collabPost: mocks.post, setGroupAnnotations: mocks.annotations, openAnnotationOverlay: mocks.open
}));
import SessionChat from './SessionChat.svelte';

const base = { available: true, host: false, peers: 1, legacyPeers: 0, annotations: true, cursor: 0, events: [] };
const chat = (seq: number, from: string, name: string, text: string, atMs = 0, own = false) => ({ seq, kind: 'chat', from, name, own, text, atMs });
beforeEach(() => {
  vi.resetAllMocks();
  mocks.snapshot.mockResolvedValue(base);
  mocks.post.mockResolvedValue(1);
  mocks.annotations.mockResolvedValue(undefined);
});
afterEach(cleanup);

it('renders chat as plain text and sends with Enter', async () => {
  mocks.snapshot.mockResolvedValueOnce({ ...base, cursor: 1, events: [chat(1, 'host', 'Office PC', '<img src=x onerror=alert(1)>')] });
  const view = render(SessionChat, { kind: 'client', sessionId: 'session-a', selfName: 'Laptop' });
  await waitFor(() => expect(screen.getByText('<img src=x onerror=alert(1)>')).toBeInTheDocument());
  expect(view.container.querySelector('.messages img')).toBeNull();
  expect(screen.getByText('Office PC (host)')).toBeInTheDocument();
  const box = screen.getByRole('textbox', { name: 'Message' });
  await waitFor(() => expect(box).toBeEnabled());
  await fireEvent.input(box, { target: { value: 'On my way' } });
  await fireEvent.keyDown(box, { key: 'Enter' });
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith({ kind: 'client', sessionId: 'session-a' }, { type: 'chat', name: 'Laptop', text: 'On my way' }));
});

it('groups consecutive messages from one sender under one name, Discord style', async () => {
  mocks.snapshot.mockResolvedValueOnce({ ...base, cursor: 4, events: [
    chat(1, 'host', 'Office PC', 'first', 0), chat(2, 'host', 'Office PC', 'second', 60_000),
    chat(3, '-', 'Laptop', 'mine', 70_000, true), chat(4, 'host', 'Office PC', 'later', 80_000)
  ] });
  const view = render(SessionChat, { kind: 'client', sessionId: 'session-a', selfName: 'Laptop' });
  await waitFor(() => expect(screen.getByText('later')).toBeInTheDocument());
  expect(view.container.querySelectorAll('.message.first')).toHaveLength(3);
  expect(view.container.querySelectorAll('.avatar')).toHaveLength(3);
  expect(screen.getAllByText('Office PC (host)')).toHaveLength(2);
  // Own messages show this computer's name, not a generic "You".
  expect(screen.getByText('Laptop')).toBeInTheDocument();
});

it('has no drawing tools and never opens the annotation overlay', async () => {
  render(SessionChat, { kind: 'client', sessionId: 'session-a' });
  await waitFor(() => expect(screen.getByRole('textbox', { name: 'Message' })).toBeEnabled());
  expect(screen.queryByText(/annotat/i)).toBeNull();
  expect(screen.queryByText(/Draw on screen/)).toBeNull();
  expect(mocks.open).not.toHaveBeenCalled();
});

it('turns drawing off for the group when hosting', async () => {
  mocks.snapshot.mockResolvedValue({ ...base, host: true });
  render(SessionChat, { kind: 'host' });
  await waitFor(() => expect(mocks.annotations).toHaveBeenCalledWith(false));
  expect(mocks.annotations).toHaveBeenCalledTimes(1);
});

it('hides chat with an update note when this engine lacks support', async () => {
  mocks.snapshot.mockResolvedValue({ ...base, available: false, peers: 0 });
  render(SessionChat, { kind: 'client', sessionId: 'session-a' });
  expect(await screen.findByText(/Update Sanser on this computer/)).toBeInTheDocument();
  expect(screen.queryByRole('textbox')).toBeNull();
});
