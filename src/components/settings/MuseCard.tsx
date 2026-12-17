import { useState } from 'react';
import type { ReactElement } from 'react';
import { labels } from '../../constants/labels';
import { useMuseTokens } from '../../hooks/useMuseTokens';
import {
  cleanTokenName,
  liveCount,
  museDayChoices,
  museLiveMax,
  sortTokens,
} from '../../lib/museTokens';
import type { MuseDayChoice } from '../../lib/museTokens';
import { Button } from '../ui/Button';
import { ErrorBanner } from '../ui/ErrorBanner';
import { Icon } from '../ui/Icon';
import { Segmented } from '../ui/Segmented';
import { TextField } from '../ui/TextField';
import { MuseNewToken } from './MuseNewToken';
import { MuseTokenRow } from './MuseTokenRow';

const dayOptions = museDayChoices.map((value) => ({
  value,
  label: labels.muse.daysChoice(Number(value)),
}));

/** The parent's read-only tokens for Muse: making one, seeing it once, and revoking. */
export function MuseCard(): ReactElement {
  const muse = useMuseTokens();
  const [name, setName] = useState<string>(labels.muse.defaultName);
  const [days, setDays] = useState<MuseDayChoice>('90');
  const now = new Date();
  const clean = cleanTokenName(name);
  const full = liveCount(muse.tokens, now) >= museLiveMax;
  const tokens = sortTokens(muse.tokens, now);

  return (
    <section id="muse" className="flex scroll-mt-20 flex-col gap-1.5">
      <h2 className="px-1 text-xs font-bold tracking-wide text-muted">{labels.muse.title}</h2>
      <div className="flex flex-col gap-3 rounded-2xl bg-surface p-4 shadow-card">
        <p className="text-xs leading-5 text-muted">{labels.muse.intro}</p>
        <ErrorBanner message={muse.error} />
        {muse.created !== null ? (
          <MuseNewToken token={muse.created.token} onPutAway={muse.putAway} />
        ) : (
          <div className="flex flex-col gap-2.5">
            <TextField label={labels.muse.name} value={name} onChange={setName} />
            <div className="flex flex-col gap-1">
              <span className="px-0.5 text-[13px] font-medium text-muted">{labels.muse.days}</span>
              <Segmented options={dayOptions} value={days} onChange={setDays} />
            </div>
            {full && <p className="text-xs text-alert">{labels.muse.tooMany}</p>}
            <Button
              disabled={muse.busy || clean === null || full}
              onClick={() => {
                if (clean !== null) {
                  muse.create(clean, Number(days));
                }
              }}
            >
              <Icon name="plus" className="size-4.5" />
              {muse.busy ? labels.muse.creating : labels.muse.create}
            </Button>
          </div>
        )}
      </div>
      <div className="overflow-hidden rounded-2xl bg-surface shadow-card">
        <p className="px-4 pt-3 text-[13px] font-bold text-muted">{labels.muse.list}</p>
        {muse.loading ? (
          <p className="px-4 py-3 text-sm text-faint">{labels.muse.loading}</p>
        ) : tokens.length === 0 ? (
          <p className="px-4 py-3 text-sm text-faint">{labels.muse.none}</p>
        ) : (
          <ul className="divide-y divide-line">
            {tokens.map((token) => (
              <MuseTokenRow key={token.id} token={token} now={now} onRevoke={muse.revoke} />
            ))}
          </ul>
        )}
      </div>
      <p className="px-1 text-xs leading-5 text-muted">{labels.muse.revokeHint}</p>
    </section>
  );
}
