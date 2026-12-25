import { get } from 'svelte/store';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { ExamPolicy } from '../lib/exam';

const mocks = vi.hoisted(() => ({
  apply: vi.fn(),
  report: vi.fn(),
  stop: vi.fn(),
  capture: vi.fn(),
  client: { serverUrl: 'https://api.sanser.app', joinExam: vi.fn(), examHeartbeat: vi.fn(), examPolicy: vi.fn(), unlockExam: vi.fn(), examScreen: vi.fn() }
}));
vi.mock('../lib/platform', () => ({
  examGuardApply: mocks.apply,
  examGuardReport: mocks.report,
  examGuardStop: mocks.stop,
  examCaptureScreen: mocks.capture
}));
vi.mock('./session', () => ({ session: { client: () => mocks.client } }));

import { createExamSeat } from './exam';

const policy = (changes: Partial<ExamPolicy> = {}): ExamPolicy => ({
  memberId: 'member-1', roomId: 'room-1', title: 'Toán', supervisorName: 'Cô Lan', roomState: 'open', memberState: 'active',
  allowedApps: [{ id: 'WINWORD.EXE', name: 'Word' }], blockAi: true, heartbeatSeconds: 5, screenSeconds: 10, ...changes
});

beforeEach(() => {
  vi.useFakeTimers();
  localStorage.clear();
  vi.resetAllMocks();
  mocks.apply.mockResolvedValue(undefined);
  mocks.stop.mockResolvedValue(undefined);
  mocks.capture.mockResolvedValue('/9j/AAA=');
  mocks.report.mockResolvedValue({ running: true, foregroundApp: 'Word', violations: [{ kind: 'left-app', detail: 'Safari' }] });
});
afterEach(() => vi.useRealTimers());

it('locks on join, reports what the guard saw and follows a pause', async () => {
  const seat = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy());
  await seat.join('ABC234', 'An', 'device-1');
  expect(mocks.apply).toHaveBeenLastCalledWith(['WINWORD.EXE'], true, false, false, 'https://api.sanser.app');
  expect(seat.active()).toBe(true);

  mocks.client.examHeartbeat.mockResolvedValue(policy({ memberState: 'paused' }));
  await vi.advanceTimersByTimeAsync(600);
  expect(mocks.client.examHeartbeat).toHaveBeenCalledWith('member-1', {
    foregroundApp: 'Word', violations: [{ kind: 'left-app', detail: 'Safari' }], screenshot: '/9j/AAA='
  });
  // Paused: nothing but Sanser, which covers the screen.
  expect(mocks.apply).toHaveBeenLastCalledWith([], true, true, false, 'https://api.sanser.app');
});

it('keeps violations while offline and unlocks when the exam ends', async () => {
  const seat = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy());
  await seat.join('ABC234', 'An', 'device-1');
  mocks.client.examHeartbeat.mockRejectedValueOnce(new Error('Unable to reach the server'));
  await vi.advanceTimersByTimeAsync(600);
  expect(get(seat).error).toBe('Unable to reach the server');
  expect(mocks.stop).not.toHaveBeenCalled();

  mocks.report.mockResolvedValue({ running: true, foregroundApp: 'Word', violations: [] });
  mocks.client.examHeartbeat.mockResolvedValue(policy({ roomState: 'ended' }));
  await vi.advanceTimersByTimeAsync(5_000);
  expect(mocks.client.examHeartbeat).toHaveBeenLastCalledWith('member-1', expect.objectContaining({ violations: [{ kind: 'left-app', detail: 'Safari' }] }));
  expect(mocks.stop).toHaveBeenCalled();
  expect(get(seat).finished).toBe('ended');
  expect(seat.active()).toBe(false);
});

it('locks again after a restart and stays strict while the server is unreachable', async () => {
  localStorage.setItem('sanser.exam.seat.v1', JSON.stringify({ memberId: 'member-1', lockedAt: Date.now() }));
  const seat = createExamSeat();
  mocks.client.examPolicy.mockRejectedValue(Object.assign(new Error('offline'), { status: 0 }));
  mocks.client.examHeartbeat.mockRejectedValue(new Error('offline'));
  await seat.resume();
  expect(mocks.apply).toHaveBeenCalledWith([], true, false, false, 'https://api.sanser.app');
  expect(get(seat).policy?.roomState).toBe('open');

  const removed = createExamSeat();
  mocks.client.examPolicy.mockRejectedValue(Object.assign(new Error('gone'), { status: 404 }));
  await removed.resume();
  expect(removed.active()).toBe(false);
});

it('a newer server gets screens every second outside the heartbeat, large while watched', async () => {
  const seat = createExamSeat();
  const live = policy({ liveScreenSeconds: 1, screenSeconds: 10 });
  mocks.client.joinExam.mockResolvedValue(live);
  mocks.client.examHeartbeat.mockResolvedValue(live);
  mocks.client.examScreen.mockRejectedValueOnce(Object.assign(new Error('send a heartbeat first'), { status: 409 })).mockResolvedValue({ liveScreenMs: 1000, screenLarge: false });
  await seat.join('ABC234', 'An', 'device-1');
  await vi.advanceTimersByTimeAsync(600);
  // The heartbeat carries no picture any more.
  expect(mocks.client.examHeartbeat).toHaveBeenCalledWith('member-1', expect.not.objectContaining({ screenshot: expect.anything() }));
  await vi.advanceTimersByTimeAsync(3_000);
  // The test web view cannot decode JPEG, so every picture counts as changed.
  expect(mocks.client.examScreen.mock.calls.length).toBeGreaterThanOrEqual(3);
  expect(mocks.client.examScreen).toHaveBeenLastCalledWith('member-1', '/9j/AAA=');
  expect(mocks.capture).toHaveBeenLastCalledWith(false);

  // Opened by the supervisor: the picture's answer speeds up the next one at once.
  mocks.client.examScreen.mockResolvedValue({ liveScreenMs: 250, screenLarge: true });
  // One more second-paced picture brings the answer; the next comes 250 ms later.
  await vi.advanceTimersByTimeAsync(1_300);
  expect(mocks.capture).toHaveBeenLastCalledWith(true);
  const before = mocks.client.examScreen.mock.calls.length;
  await vi.advanceTimersByTimeAsync(1_000);
  expect(mocks.client.examScreen.mock.calls.length - before).toBeGreaterThanOrEqual(3);

  // Closed again: back to one small picture a second.
  mocks.client.examScreen.mockResolvedValue({ liveScreenMs: 1000, screenLarge: false });
  await vi.advanceTimersByTimeAsync(1_500);
  expect(mocks.capture).toHaveBeenLastCalledWith(false);

  mocks.client.examHeartbeat.mockResolvedValue(policy({ roomState: 'ended' }));
  await vi.advanceTimersByTimeAsync(5_000);
  const sent = mocks.client.examScreen.mock.calls.length;
  await vi.advanceTimersByTimeAsync(3_000);
  expect(mocks.client.examScreen.mock.calls.length).toBe(sent);
});

const unlock = { salt: 'AAECAwQFBgcICQoLDA0ODw==', hash: '7zlNmKeyQK+qOwTP1VPS4oD+8R31S77kGKQ0V3wl/rk=', iterations: 1000 };

it('the emergency code unlocks through the server, and a wrong code does not', async () => {
  vi.useRealTimers();
  const seat = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy({ unlock }));
  await seat.join('84DWNR', 'An', 'device-1');
  mocks.client.unlockExam.mockRejectedValueOnce(Object.assign(new Error('the unlock code is not right'), { status: 422 }));
  expect(await seat.unlock('ab3k-9mzq')).toBe(false);
  expect(seat.active()).toBe(true);
  mocks.client.unlockExam.mockResolvedValueOnce(policy({ memberState: 'removed' }));
  expect(await seat.unlock('ab3k-9mzq')).toBe(true);
  expect(mocks.client.unlockExam).toHaveBeenLastCalledWith('member-1', 'AB3K9MZQ');
  expect(get(seat).finished).toBe('unlocked');
  expect(seat.active()).toBe(false);
  expect(mocks.stop).toHaveBeenCalled();
});

it('without the server the stored hash decides, even after a restart', async () => {
  vi.useRealTimers();
  const first = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy({ unlock }));
  await first.join('84DWNR', 'An', 'device-1');
  // A new store, as after Sanser restarts; the network is down.
  const seat = createExamSeat();
  mocks.client.unlockExam.mockRejectedValue(Object.assign(new Error('Unable to reach the server'), { status: 0 }));
  expect(await seat.unlock('WRONGCOD')).toBe(false);
  expect(seat.active()).toBe(true);
  expect(await seat.unlock('AB3K 9MZQ')).toBe(true);
  expect(get(seat).finished).toBe('unlocked');
  expect(seat.active()).toBe(false);
});

it('enforces internet blocking and reports AI terminal, AI extension and network state', async () => {
  const seat = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy({ blockNetwork: true }));
  mocks.report.mockResolvedValue({
    running: true,
    foregroundApp: 'Code',
    network: 'firewall',
    violations: [
      { kind: 'ai-cli', detail: 'node: @anthropic-ai/claude-code' },
      { kind: 'ai-extension', detail: 'Code: GitHub Copilot Chat' },
      { kind: 'network-changed', detail: 'Windows proxy' }
    ]
  });
  await seat.join('ABC234', 'An', 'device-1');
  expect(mocks.apply).toHaveBeenLastCalledWith(['WINWORD.EXE'], true, false, true, 'https://api.sanser.app');

  mocks.client.examHeartbeat.mockResolvedValue(policy({ blockNetwork: true }));
  await vi.advanceTimersByTimeAsync(600);
  expect(mocks.client.examHeartbeat).toHaveBeenCalledWith('member-1', {
    foregroundApp: 'Code',
    network: 'firewall',
    screenshot: '/9j/AAA=',
    violations: [
      { kind: 'ai-cli', detail: 'node: @anthropic-ai/claude-code' },
      { kind: 'ai-extension', detail: 'Code: GitHub Copilot Chat' },
      { kind: 'network-changed', detail: 'Windows proxy' }
    ]
  });
});

it('automatically pauses the student computer immediately when AI is detected', async () => {
  const seat = createExamSeat();
  mocks.client.joinExam.mockResolvedValue(policy({ autoPauseAi: true }));
  mocks.report.mockResolvedValue({
    running: true,
    foregroundApp: 'Code',
    network: 'off',
    violations: [{ kind: 'ai-extension', detail: 'Code: Codex' }]
  });
  // Even if the heartbeat takes time or the server answers paused next, local pause fires at once.
  mocks.client.examHeartbeat.mockResolvedValue(policy({ autoPauseAi: true, memberState: 'paused' }));
  await seat.join('ABC234', 'An', 'device-1');
  await vi.advanceTimersByTimeAsync(600);
  expect(mocks.apply).toHaveBeenLastCalledWith([], true, true, false, 'https://api.sanser.app');
  expect(get(seat).policy?.memberState).toBe('paused');
});
