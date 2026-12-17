import type { ReactElement } from 'react';
import { labels } from '../../constants/labels';
import { isFullScope, tokenDay, tokenState } from '../../lib/museTokens';
import type { MuseToken } from '../../lib/museTokens';
import { ConfirmChip } from '../ui/ConfirmChip';

type MuseTokenRowProps = {
  readonly token: MuseToken;
  readonly now: Date;
  readonly onRevoke: (id: string) => void;
};

/** One token: its name, until when it is good, when it was last used, and revoking it. */
export function MuseTokenRow({ token, now, onRevoke }: MuseTokenRowProps): ReactElement {
  const state = tokenState(token, now);
  const when =
    state === 'revoked' && token.revokedAt !== null
      ? labels.muse.revoked(tokenDay(token.revokedAt))
      : state === 'expired'
        ? labels.muse.expired(tokenDay(token.expiresAt))
        : labels.muse.expires(tokenDay(token.expiresAt));
  const used =
    token.lastUsedAt === null
      ? labels.muse.neverUsed
      : labels.muse.lastUsed(tokenDay(token.lastUsedAt));
  return (
    <li className="flex min-h-14 items-center gap-3 px-4 py-2.5">
      <div
        className={`flex min-w-0 flex-1 flex-col gap-0.5 ${state === 'live' ? '' : 'opacity-60'}`}
      >
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate text-[15px] font-medium">{token.name}</span>
          <span
            className={`shrink-0 rounded-full px-2 py-0.5 text-[11px] font-bold ${
              isFullScope(token) ? 'bg-alert-soft text-alert' : 'bg-primary-soft text-primary'
            }`}
          >
            {isFullScope(token) ? labels.muse.scope.full : labels.muse.scope.read}
          </span>
        </span>
        <span className={`text-xs ${state === 'live' ? 'text-muted' : 'text-alert'}`}>{when}</span>
        <span className="text-xs text-faint">
          {labels.muse.created(tokenDay(token.createdAt))} · {used}
        </span>
      </div>
      {state === 'live' && (
        <ConfirmChip
          label={labels.muse.revoke}
          confirmLabel={labels.muse.confirmRevoke}
          onConfirm={() => {
            onRevoke(token.id);
          }}
        />
      )}
    </li>
  );
}
