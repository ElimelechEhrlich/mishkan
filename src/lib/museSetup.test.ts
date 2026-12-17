import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { museConnection, setupMessageBody } from './museSetup';
import type { MuseToken } from './museTokens';

const now = new Date('2026-12-17T16:00:00Z');

function token(over: Partial<MuseToken>): MuseToken {
  return {
    id: 'a',
    name: 'Muse',
    scope: 'full',
    createdAt: '2026-12-10T10:00:00Z',
    expiresAt: '2027-03-10T10:00:00Z',
    lastUsedAt: null,
    revokedAt: null,
    ...over,
  };
}

describe('setupMessageBody', () => {
  it('takes the text between the two lines of dashes', () => {
    expect(setupMessageBody('# title\n\nintro\n\n---\n\nhello\nworld\n\n---\n')).toBe(
      'hello\nworld',
    );
  });

  it('keeps everything when there are no dashes', () => {
    expect(setupMessageBody('  just text \n')).toBe('just text');
  });

  it('reads the package message: the repository, no key, no dashes', () => {
    const file = readFileSync(new URL('../../muse-package/SETUP_MESSAGE.md', import.meta.url), {
      encoding: 'utf8',
    });
    const body = setupMessageBody(file);
    expect(body).toContain('https://github.com/ElimelechEhrlich/mishkan/tree/main/muse-package');
    expect(body).toContain('api_hosts');
    expect(body).not.toMatch(/mishkan_[0-9a-f]{64}/);
    expect(body).not.toMatch(/^---$/m);
    // The signing key's fingerprint is filled in by scripts/muse-package-sign.mjs --init.
    expect(body).not.toContain('FINGERPRINT-PENDING');
    expect(body).toMatch(/[0-9a-f]{64}/);
    expect(body.startsWith('אני משתמש/ת')).toBe(true);
  });
});

describe('museConnection', () => {
  it('has nothing to say without a live token', () => {
    expect(museConnection([], now)).toEqual({ kind: 'none' });
    expect(
      museConnection(
        [
          token({ revokedAt: '2026-12-11T00:00:00Z', lastUsedAt: '2026-12-11T00:00:00Z' }),
          token({ id: 'b', expiresAt: '2026-12-16T00:00:00Z' }),
        ],
        now,
      ),
    ).toEqual({ kind: 'none' });
  });

  it('waits until Muse uses the newest live token', () => {
    expect(
      museConnection(
        [
          token({ id: 'old', name: 'old', lastUsedAt: '2026-12-12T00:00:00Z' }),
          token({ id: 'new', name: 'new', createdAt: '2026-12-17T15:00:00Z' }),
        ],
        now,
      ),
    ).toEqual({ kind: 'waiting', name: 'new' });
  });

  it('is connected once the newest live token was used', () => {
    expect(
      museConnection(
        [
          token({
            id: 'new',
            createdAt: '2026-12-17T15:00:00Z',
            lastUsedAt: '2026-12-17T15:30:00Z',
          }),
          token({
            id: 'gone',
            createdAt: '2026-12-17T15:59:00Z',
            revokedAt: '2026-12-17T15:59:30Z',
          }),
        ],
        now,
      ),
    ).toEqual({ kind: 'connected', name: 'Muse', lastUsedAt: '2026-12-17T15:30:00Z' });
  });
});
