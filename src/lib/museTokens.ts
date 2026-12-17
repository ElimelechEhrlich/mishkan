/** A Muse token as the app may see it: never its value or its hash. */
export type MuseToken = {
  readonly id: string;
  readonly name: string;
  readonly scope: string;
  readonly createdAt: string;
  readonly expiresAt: string;
  readonly lastUsedAt: string | null;
  readonly revokedAt: string | null;
};

export type MuseTokenState = 'live' | 'expired' | 'revoked';

/** What a token may do: read only, or everything the parent can do in the app. */
export const museScopes = ['read', 'full'] as const;
export type MuseScope = (typeof museScopes)[number];

export function isFullScope(token: MuseToken): boolean {
  return token.scope === 'full';
}

/** How long a new token lives, in days, as offered; the database allows 1 to 365. */
export const museDayChoices = ['30', '90', '365'] as const;
export type MuseDayChoice = (typeof museDayChoices)[number];

/** The longest name the database keeps. */
export const museNameMax = 60;

/** The most live tokens a parent may hold, as the database counts them. */
export const museLiveMax = 5;

/** Where the token belongs; the shape the database makes, and checks again. */
export const museTokenPattern = /^mishkan_[0-9a-f]{64}$/;

export function tokenState(token: MuseToken, now: Date): MuseTokenState {
  if (token.revokedAt !== null) {
    return 'revoked';
  }
  return new Date(token.expiresAt).getTime() <= now.getTime() ? 'expired' : 'live';
}

/** The name as it will be kept, or null when it cannot be kept. */
export function cleanTokenName(name: string): string | null {
  const clean = name.trim();
  return clean.length === 0 || clean.length > museNameMax ? null : clean;
}

/** Live tokens first, then the rest; newest first within each. */
export function sortTokens(tokens: readonly MuseToken[], now: Date): MuseToken[] {
  return [...tokens].sort((a, b) => {
    const live = Number(tokenState(b, now) === 'live') - Number(tokenState(a, now) === 'live');
    return live !== 0 ? live : b.createdAt.localeCompare(a.createdAt);
  });
}

export function liveCount(tokens: readonly MuseToken[], now: Date): number {
  return tokens.filter((token) => tokenState(token, now) === 'live').length;
}

const dayFormat = new Intl.DateTimeFormat('he-IL', {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
  timeZone: 'Asia/Jerusalem',
});

/** A day for the list of tokens, in the household's time: "17 בדצמ׳ 2026". */
export function tokenDay(iso: string): string {
  return dayFormat.format(new Date(iso));
}
