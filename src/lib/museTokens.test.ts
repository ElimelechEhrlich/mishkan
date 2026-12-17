import { describe, expect, it } from 'vitest';
import {
  cleanTokenName,
  isFullScope,
  liveCount,
  museTokenPattern,
  sortTokens,
  tokenDay,
  tokenState,
} from './museTokens';
import type { MuseToken } from './museTokens';

const now = new Date('2026-12-17T12:00:00Z');

function token(id: string, changes: Partial<MuseToken> = {}): MuseToken {
  return {
    id,
    name: id,
    scope: 'read',
    createdAt: '2026-12-01T10:00:00Z',
    expiresAt: '2027-03-01T10:00:00Z',
    lastUsedAt: null,
    revokedAt: null,
    ...changes,
  };
}

describe('tokenState', () => {
  it('is live until it ends, and revoked wins over everything', () => {
    expect(tokenState(token('a'), now)).toBe('live');
    expect(tokenState(token('a', { expiresAt: '2026-12-17T12:00:00Z' }), now)).toBe('expired');
    expect(tokenState(token('a', { expiresAt: '2026-12-17T12:00:01Z' }), now)).toBe('live');
    expect(tokenState(token('a', { revokedAt: '2026-12-10T00:00:00Z' }), now)).toBe('revoked');
    expect(
      tokenState(
        token('a', { revokedAt: '2026-12-10T00:00:00Z', expiresAt: '2026-12-11T00:00:00Z' }),
        now,
      ),
    ).toBe('revoked');
  });
});

describe('cleanTokenName', () => {
  it('trims, and refuses an empty or too long name', () => {
    expect(cleanTokenName('  Muse  ')).toBe('Muse');
    expect(cleanTokenName('   ')).toBeNull();
    expect(cleanTokenName('x'.repeat(60))).toBe('x'.repeat(60));
    expect(cleanTokenName('x'.repeat(61))).toBeNull();
  });
});

describe('sortTokens and liveCount', () => {
  it('puts live tokens first, newest first, and counts only live ones', () => {
    const tokens = [
      token('old-live', { createdAt: '2026-11-01T00:00:00Z' }),
      token('revoked', { createdAt: '2026-12-15T00:00:00Z', revokedAt: '2026-12-16T00:00:00Z' }),
      token('new-live', { createdAt: '2026-12-10T00:00:00Z' }),
      token('expired', { createdAt: '2026-12-16T00:00:00Z', expiresAt: '2026-12-17T00:00:00Z' }),
    ];
    expect(sortTokens(tokens, now).map((item) => item.id)).toEqual([
      'new-live',
      'old-live',
      'expired',
      'revoked',
    ]);
    expect(liveCount(tokens, now)).toBe(2);
  });
});

describe('museTokenPattern', () => {
  it('matches the shape the database makes, and nothing else', () => {
    expect(museTokenPattern.test(`mishkan_${'a1'.repeat(32)}`)).toBe(true);
    expect(museTokenPattern.test(`mishkan_${'A1'.repeat(32)}`)).toBe(false);
    expect(museTokenPattern.test(`mishkan_${'a'.repeat(63)}`)).toBe(false);
    expect(museTokenPattern.test(`Bearer mishkan_${'a'.repeat(64)}`)).toBe(false);
  });
});

describe('tokenDay', () => {
  it('shows the day in the household time zone', () => {
    // 23:30 in UTC is already the next day in Israel.
    expect(tokenDay('2026-12-17T23:30:00Z')).toContain('18');
  });
});

describe('isFullScope', () => {
  it('is true only for a full token', () => {
    expect(isFullScope(token('a'))).toBe(false);
    expect(isFullScope(token('a', { scope: 'full' }))).toBe(true);
  });
});
