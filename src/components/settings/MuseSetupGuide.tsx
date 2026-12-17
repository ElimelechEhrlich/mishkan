import type { ReactElement } from 'react';
import { labels } from '../../constants/labels';
import { museSetupFile } from '../../constants/museSetup';
import { useCopyText } from '../../hooks/useCopyText';
import { connectionMoment, museConnection, setupMessageBody } from '../../lib/museSetup';
import type { MuseToken } from '../../lib/museTokens';
import { Button } from '../ui/Button';
import { Icon } from '../ui/Icon';

type MuseSetupGuideProps = {
  readonly tokens: readonly MuseToken[];
  readonly now: Date;
  readonly checking: boolean;
  readonly onCheck: () => void;
};

const setupMessage = setupMessageBody(museSetupFile);
const guide = labels.muse.guide;

/** Connecting Muse in plain words: what it is for, what stays private, three steps, a check. */
export function MuseSetupGuide({
  tokens,
  now,
  checking,
  onCheck,
}: MuseSetupGuideProps): ReactElement {
  const { copied, copy } = useCopyText();
  const connection = museConnection(tokens, now);
  const status =
    connection.kind === 'none'
      ? guide.none
      : connection.kind === 'waiting'
        ? guide.waiting(connection.name)
        : guide.connected(connection.name, connectionMoment(connection.lastUsedAt));

  return (
    <div className="flex flex-col gap-3 rounded-2xl bg-surface p-4 shadow-card">
      <div className="flex flex-col gap-2">
        <p className="text-[15px] font-bold text-ink">{guide.title}</p>
        <p className="text-xs leading-5 text-muted">{guide.why}</p>
        <p className="text-xs leading-5 text-ink">{guide.role}</p>
        <ul className="flex flex-col gap-1.5">
          {guide.can.map((line) => (
            <li key={line} className="flex gap-2 text-xs leading-5 text-ink">
              <Icon name="check" className="mt-0.5 size-3.5 shrink-0 text-primary" />
              {line}
            </li>
          ))}
        </ul>
        <p className="text-xs leading-5 text-muted">{guide.outcome}</p>
      </div>
      <div className="flex flex-col gap-1">
        <p className="text-[13px] font-bold text-ink">{guide.privateTitle}</p>
        <p className="flex gap-2 text-xs leading-5 text-muted">
          <Icon name="lock" className="mt-0.5 size-3.5 shrink-0 text-faint" />
          {guide.private}
        </p>
      </div>
      <div className="flex flex-col gap-1.5">
        <p className="text-[13px] font-bold text-ink">{guide.stepsTitle}</p>
        <a
          href={guide.downloadUrl}
          target="_blank"
          rel="noopener noreferrer"
          className="flex items-center gap-1.5 text-xs font-medium text-primary underline-offset-2 hover:underline"
        >
          <Icon name="download" className="size-3.5 shrink-0" />
          {guide.download}
        </a>
        <ol className="flex flex-col gap-1.5">
          {guide.steps.map((line, at) => (
            <li key={line} className="flex gap-2 text-xs leading-5 text-ink">
              <span className="flex size-5 shrink-0 items-center justify-center rounded-full bg-primary-soft text-[11px] font-bold text-primary">
                {at + 1}
              </span>
              {line}
            </li>
          ))}
        </ol>
      </div>
      <p
        className={`rounded-xl p-3 text-xs leading-5 ${
          connection.kind === 'connected' ? 'bg-primary-soft text-primary' : 'bg-paper text-muted'
        }`}
        role="status"
      >
        {status}
      </p>
      <div className="flex flex-col gap-2">
        <Button
          variant="soft"
          onClick={() => {
            copy(setupMessage);
          }}
        >
          <Icon name={copied ? 'check' : 'copy'} className="size-4.5" />
          {copied ? guide.copiedSetup : guide.copySetup}
        </Button>
        <p className="px-1 text-[11px] text-faint">{guide.setupNote}</p>
        <Button variant="ghost" disabled={checking} onClick={onCheck}>
          {checking ? guide.checking : guide.check}
        </Button>
      </div>
    </div>
  );
}
