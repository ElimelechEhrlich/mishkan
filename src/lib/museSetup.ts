import { tokenState } from './museTokens';
import type { MuseToken } from './museTokens';

/**
 * The message a parent pastes into Muse: the text between the two "---" lines of
 * muse-package/SETUP_MESSAGE.md, so the app and the public package never differ.
 */
export function setupMessageBody(markdown: string): string {
  const lines = markdown.split(/\r?\n/);
  const first = lines.findIndex((line) => line.trim() === '---');
  const second = lines.findIndex((line, at) => at > first && line.trim() === '---');
  if (first === -1 || second === -1) {
    return markdown.trim();
  }
  return lines
    .slice(first + 1, second)
    .join('\n')
    .trim();
}

/** Whether Muse has used the parent's newest live token yet. */
export type MuseConnection =
  | { readonly kind: 'none' }
  | { readonly kind: 'waiting'; readonly name: string }
  | { readonly kind: 'connected'; readonly name: string; readonly lastUsedAt: string };

export function museConnection(tokens: readonly MuseToken[], now: Date): MuseConnection {
  const newest = tokens
    .filter((token) => tokenState(token, now) === 'live')
    .reduce<MuseToken | null>(
      (best, token) => (best === null || token.createdAt > best.createdAt ? token : best),
      null,
    );
  if (newest === null) {
    return { kind: 'none' };
  }
  return newest.lastUsedAt === null
    ? { kind: 'waiting', name: newest.name }
    : { kind: 'connected', name: newest.name, lastUsedAt: newest.lastUsedAt };
}

const momentFormat = new Intl.DateTimeFormat('he-IL', {
  day: 'numeric',
  month: 'short',
  hour: '2-digit',
  minute: '2-digit',
  timeZone: 'Asia/Jerusalem',
});

/** When Muse last used the token, in the household's time: "17 בדצמ׳, 18:05". */
export function connectionMoment(iso: string): string {
  return momentFormat.format(new Date(iso));
}
