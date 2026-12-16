import { useEffect, useState } from 'react';
import type { ReactElement, SyntheticEvent } from 'react';
import { Link } from 'react-router';
import { labels } from '../../constants/labels';
import { isSoundFile } from '../../lib/audio';
import { useQuickAsk } from '../../hooks/useQuickAsk';
import { useVoiceMessage } from '../../hooks/useVoiceMessage';
import { Icon } from '../ui/Icon';
import { MicButton } from './MicButton';
import { VoiceStrip } from './VoiceStrip';

/**
 * A line at the bottom of a screen to write to the assistant without leaving it: the answer
 * opens right above the line, with its buttons to what was done, and closes with ×. The
 * conversation keeps it, to go on there.
 */
type ChatBarProps = {
  /** Shows a "+" at the start of the bar that opens the add sheet. */
  readonly onNewItem?: () => void;
};

export function ChatBar({ onNewItem }: ChatBarProps): ReactElement {
  const quick = useQuickAsk();
  const [draft, setDraft] = useState('');
  const [photo, setPhoto] = useState<File | null>(null);
  const [preview, setPreview] = useState<string | null>(null);
  // An attached recording is a call to hear, not a picture to show.
  const isCall = photo !== null && isSoundFile(photo);
  const voice = useVoiceMessage(quick.askVoice);

  // A small picture of the attached photo, let go once it is sent or removed.
  useEffect(() => {
    if (photo === null) {
      setPreview(null);
      return;
    }
    if (isSoundFile(photo)) {
      setPreview(null);
      return;
    }
    const url = URL.createObjectURL(photo);
    setPreview(url);
    return (): void => {
      URL.revokeObjectURL(url);
    };
  }, [photo]);

  const canSend = (draft.trim() !== '' || photo !== null) && !quick.sending;

  function handleSubmit(event: SyntheticEvent<HTMLFormElement>): void {
    event.preventDefault();
    if (!canSend) {
      return;
    }
    quick.ask(draft, photo);
    setDraft('');
    setPhoto(null);
  }

  const open = quick.sending || quick.answer !== null || quick.error !== null;

  return (
    <div className="flex flex-col gap-2">
      {open && (
        <section className="flex max-h-[45dvh] animate-fade-in flex-col gap-2 overflow-y-auto rounded-2xl bg-surface p-3.5 shadow-halo">
          <div className="flex items-start gap-2">
            <p className="min-w-0 flex-1 text-[13px] font-medium text-muted">
              {quick.answer?.question ?? (quick.sending ? labels.assistant.thinking : '')}
            </p>
            {(!quick.sending || quick.working) && (
              <button
                type="button"
                aria-label={labels.actions.close}
                onClick={quick.close}
                className="-m-1.5 flex size-9 shrink-0 items-center justify-center rounded-full text-muted transition active:scale-90 active:bg-line"
              >
                <Icon name="close" className="size-4.5" />
              </button>
            )}
          </div>
          {quick.sending && (
            <span className="flex gap-1 py-1" aria-hidden>
              <span className="size-2 animate-pulse rounded-full bg-primary/60" />
              <span className="size-2 animate-pulse rounded-full bg-primary/60 [animation-delay:150ms]" />
              <span className="size-2 animate-pulse rounded-full bg-primary/60 [animation-delay:300ms]" />
            </span>
          )}
          {quick.working && (
            <p className="animate-fade-in text-xs text-muted">{labels.assistant.workingQuick}</p>
          )}
          {quick.error !== null && <p className="text-[14px] text-alert">{quick.error}</p>}
          {quick.answer !== null && (
            <>
              <p className="text-[15px] leading-relaxed whitespace-pre-wrap">
                {quick.answer.reply}
              </p>
              <span className="flex flex-wrap gap-1.5">
                {quick.answer.links.map((link) => (
                  <Link
                    key={link.path}
                    to={link.path}
                    className="inline-flex min-h-8 max-w-full items-center gap-1 rounded-full bg-primary-soft ps-3 pe-2 text-[13px] font-medium text-primary transition active:scale-[0.97]"
                  >
                    <span className="truncate">{link.title}</span>
                    <Icon name="forward" className="size-3.5 shrink-0" />
                  </Link>
                ))}
                <Link
                  to="/assistant"
                  className="inline-flex min-h-8 items-center gap-1 rounded-full px-3 text-[13px] font-medium text-muted transition active:scale-[0.97]"
                >
                  <Icon name="chat" className="size-3.5" />
                  {labels.assistant.continue}
                </Link>
              </span>
            </>
          )}
        </section>
      )}
      {voice.error !== null && <p className="text-[13px] text-alert">{voice.error}</p>}
      {(preview !== null || isCall) && (
        <div className="flex items-center gap-2.5">
          {preview !== null ? (
            <img src={preview} alt="" className="size-11 rounded-xl object-cover shadow-card" />
          ) : (
            <span className="flex size-11 shrink-0 items-center justify-center rounded-xl bg-primary-soft text-primary">
              <Icon name="phone" className="size-5" />
            </span>
          )}
          <p className="flex min-w-0 flex-1 flex-col text-[13px] text-muted">
            {isCall && <span className="truncate font-medium text-ink">{photo.name}</span>}
            {isCall ? labels.assistant.callReady : labels.assistant.photoReady}
          </p>
          <button
            type="button"
            aria-label={labels.assistant.removePhoto}
            onClick={() => {
              setPhoto(null);
            }}
            className="flex size-9 items-center justify-center rounded-full text-muted transition active:scale-90"
          >
            <Icon name="close" className="size-4.5" />
          </button>
        </div>
      )}
      <form onSubmit={handleSubmit} className="flex items-center gap-1.5">
        {onNewItem !== undefined && (
          <button
            type="button"
            aria-label={labels.actions.newItem}
            onClick={onNewItem}
            className="flex size-11 shrink-0 items-center justify-center rounded-2xl bg-primary text-white shadow-float transition active:scale-90"
          >
            <Icon name="plus" className="size-6" />
          </button>
        )}
        <Link
          to="/assistant"
          aria-label={labels.assistant.open}
          className="flex size-11 shrink-0 items-center justify-center rounded-full bg-primary-soft text-primary shadow-halo transition active:scale-90"
        >
          <Icon name="chat" className="size-5.5" />
        </Link>
        {voice.active ? (
          <VoiceStrip
            elapsed={voice.elapsed}
            locked={voice.locked}
            aiming={voice.aiming}
            onCancel={voice.cancel}
          />
        ) : (
          // The clip sits inside the field, at its end, so the field takes the whole width.
          <div className="flex min-h-11 min-w-0 flex-1 items-center rounded-full border border-line bg-surface shadow-card focus-within:border-primary">
            <input
              value={draft}
              dir="auto"
              aria-label={labels.assistant.barPlaceholder}
              placeholder={isCall ? labels.assistant.callDetails : labels.assistant.barPlaceholder}
              enterKeyHint="send"
              onChange={(event) => {
                setDraft(event.target.value);
              }}
              className="min-h-11 min-w-0 flex-1 bg-transparent ps-4 pe-1 text-[15px] outline-none"
            />
            <label
              aria-label={labels.assistant.attach}
              className="me-1 flex size-9 shrink-0 cursor-pointer items-center justify-center rounded-full text-muted transition active:scale-90 active:bg-primary-soft active:text-primary"
            >
              <Icon name="clip" className="size-5" />
              <input
                type="file"
                accept="image/*,audio/*"
                className="sr-only"
                onChange={(event) => {
                  setPhoto(event.target.files?.[0] ?? null);
                  event.target.value = '';
                }}
              />
            </label>
          </div>
        )}
        {/* With nothing written, the microphone stands where the send button goes. */}
        {draft.trim() === '' && photo === null && !quick.sending ? (
          <MicButton voice={voice} />
        ) : (
          <button
            type="submit"
            aria-label={labels.assistant.send}
            disabled={!canSend}
            className="flex size-11 shrink-0 items-center justify-center rounded-full bg-primary-soft text-primary transition active:scale-90 disabled:text-faint"
          >
            <Icon name="send" className="size-5" />
          </button>
        )}
      </form>
    </div>
  );
}
