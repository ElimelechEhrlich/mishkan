import type { ReactElement } from 'react';
import { labels } from '../../constants/labels';
import { useCopyText } from '../../hooks/useCopyText';
import { Button } from '../ui/Button';
import { Icon } from '../ui/Icon';

type MuseNewTokenProps = {
  readonly token: string;
  readonly onPutAway: () => void;
};

/** The token just made, shown this once, with a warning and a copy button. */
export function MuseNewToken({ token, onPutAway }: MuseNewTokenProps): ReactElement {
  const { copied, copy } = useCopyText();
  return (
    <div className="flex flex-col gap-3 rounded-xl bg-alert-soft p-3" role="alert">
      <p className="text-sm font-bold text-alert">{labels.muse.newTitle}</p>
      <p className="text-xs leading-5 text-ink">{labels.muse.newWarning}</p>
      <code
        dir="ltr"
        className="block rounded-lg bg-surface p-2 font-mono text-xs break-all text-ink select-all"
      >
        {token}
      </code>
      <div className="flex gap-2">
        <Button
          onClick={() => {
            copy(token);
          }}
        >
          <Icon name={copied ? 'check' : 'copy'} className="size-4.5" />
          {copied ? labels.muse.copied : labels.muse.copy}
        </Button>
        <Button variant="ghost" onClick={onPutAway}>
          {labels.muse.putAway}
        </Button>
      </div>
    </div>
  );
}
