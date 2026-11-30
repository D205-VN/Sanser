import { describe, expect, it } from 'vitest';
import { normalizeFriendCode, shareLevel, shareableComputers, sortFriends } from './friends';
import type { Device, Friend } from './types';

const friend = (id: string, name: string, state: Friend['state'], shared: Friend['shared'] = []): Friend => ({ id, name, state, createdAt: 1, shared });

describe('friends', () => {
  it('reads a friend code however it is typed and refuses look-alike characters', () => {
    expect(normalizeFriendCode('abcd-2345')).toBe('ABCD2345');
    expect(normalizeFriendCode(' ABCD 2345 ')).toBe('ABCD2345');
    expect(normalizeFriendCode('ABCD-0123')).toBeNull();
    expect(normalizeFriendCode('ABCD-OI23')).toBeNull();
    expect(normalizeFriendCode('ABC-2345')).toBeNull();
  });

  it('tells what a friend may do on each computer', () => {
    const bob = friend('f1', 'Bob', 'accepted', [{ hostDeviceId: 'h1', allowControl: true }, { hostDeviceId: 'h2', allowControl: false }]);
    expect(shareLevel(bob, 'h1')).toBe('control');
    expect(shareLevel(bob, 'h2')).toBe('view');
    expect(shareLevel(bob, 'h3')).toBe('none');
  });

  it('offers only host records to share and lists requests for you first', () => {
    const devices = [
      { id: 'c', name: 'B client', deviceRole: 'client' },
      { id: 'h', name: 'Z host', deviceRole: 'host' },
      { id: 'a', name: 'A host', deviceRole: 'host' }
    ] as Device[];
    expect(shareableComputers(devices).map((device) => device.id)).toEqual(['a', 'h']);
    const sorted = sortFriends([friend('1', 'Ann', 'outgoing'), friend('2', 'Cat', 'accepted'), friend('3', 'Bo', 'incoming'), friend('4', 'Al', 'accepted')]);
    expect(sorted.map((item) => item.id)).toEqual(['3', '4', '2', '1']);
  });
});
