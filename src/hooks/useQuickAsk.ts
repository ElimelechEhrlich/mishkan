import { useCallback, useEffect, useState } from 'react';
import { labels } from '../constants/labels';
import { toMessage, withTimeout } from '../lib/errors';
import type { AnswerLink } from '../lib/format';
import { announceItemsChanged } from '../lib/itemChanges';
import {
  AssistantNotEnabled,
  askWith,
  attachmentOf,
  getTurn,
  newTurnIds,
} from '../services/assistantService';
import type { Asked, TurnIds } from '../services/assistantService';
import { answerPollMs, answerWaitMs } from './useAssistant';

/** An answer shown where the question was written, without opening the conversation. */
export type QuickAnswer = {
  readonly question: string;
  readonly reply: string;
  readonly links: readonly AnswerLink[];
};

export type UseQuickAsk = {
  readonly sending: boolean;
  /** The answer is worked out on the server: it waits in the conversation if the screen is left. */
  readonly working: boolean;
  /** The last answer, until it is closed. */
  readonly answer: QuickAnswer | null;
  readonly error: string | null;
  /** Asks, with a photo or a recorded call attached. */
  readonly ask: (message: string, photo: File | null) => void;
  /** Sends a voice message; the assistant hears it, tone and all. */
  readonly askVoice: (recording: Blob, seconds: number) => void;
  readonly close: () => void;
};

/** How long sending may take: the photo or recording kept, and the message received. */
const receiveMs = 60000;

/**
 * A question to the assistant from a line on a screen. It goes into the same conversation (the
 * server keeps it, and works the answer out even if the screen is left), and its answer shows
 * in place, to close when read.
 */
export function useQuickAsk(): UseQuickAsk {
  const [sending, setSending] = useState(false);
  /** The ids of a question received and waiting for its answer, and since when. */
  const [awaiting, setAwaiting] = useState<{
    readonly ids: TurnIds;
    readonly since: number;
    readonly question: (heard: string | null) => string;
  } | null>(null);
  const [answer, setAnswer] = useState<QuickAnswer | null>(null);
  const [error, setError] = useState<string | null>(null);

  // Looks for the answer every couple of seconds while the screen is shown.
  useEffect(() => {
    if (awaiting === null) {
      return;
    }
    let active = true;
    let checking = false;
    const check = (): void => {
      if (checking || document.visibilityState !== 'visible') {
        return;
      }
      checking = true;
      getTurn(awaiting.ids.replyId)
        .then(async (reply) => {
          if (!active) {
            return;
          }
          if (reply === null) {
            if (Date.now() - awaiting.since >= answerWaitMs) {
              setAwaiting(null);
              setError(labels.assistant.noAnswer);
            }
            return;
          }
          // The parent's line, with what was heard in a voice message or a call.
          const asked = await getTurn(awaiting.ids.turnId).catch(() => null);
          const heard =
            asked === null
              ? null
              : (asked.text
                  .replace(/^(🎤|📞)\s*/u, '')
                  .split('\n')
                  .at(0) ?? null);
          setAnswer({
            question: awaiting.question(heard === '' ? null : heard),
            reply: reply.text,
            links: reply.links,
          });
          setAwaiting(null);
          announceItemsChanged();
        })
        .catch(() => undefined)
        .finally(() => {
          checking = false;
        });
    };
    const timer = window.setInterval(check, answerPollMs);
    document.addEventListener('visibilitychange', check);
    check();
    return (): void => {
      active = false;
      window.clearInterval(timer);
      document.removeEventListener('visibilitychange', check);
    };
  }, [awaiting]);

  const run = useCallback(
    (
      asking: (ids: TurnIds) => Promise<Asked>,
      question: (heard: string | null) => string,
    ): void => {
      const ids = newTurnIds();
      setSending(true);
      setError(null);
      setAnswer(null);
      setAwaiting(null);
      withTimeout(asking(ids), receiveMs)
        .then((asked) => {
          if (asked.accepted) {
            setAwaiting({ ids, since: Date.now(), question });
            return;
          }
          setAnswer({ question: question(asked.heard), reply: asked.reply, links: asked.links });
          if (asked.changed) {
            announceItemsChanged();
          }
        })
        .catch((caught: unknown) => {
          setError(
            caught instanceof AssistantNotEnabled
              ? labels.assistant.notEnabled
              : `${labels.assistant.failed} (${toMessage(caught)})`,
          );
        })
        .finally(() => {
          setSending(false);
        });
    },
    [],
  );

  const ask = useCallback(
    (message: string, photo: File | null): void => {
      const question = message.trim();
      if (question === '' && photo === null) {
        return;
      }
      const attachment = attachmentOf(photo);
      run(
        (ids) => askWith(question, attachment, ids),
        (heard) =>
          attachment === null
            ? question
            : attachment.kind === 'call'
              ? `📞 ${heard ?? labels.assistant.callMessage}`
              : `📷 ${question}`.trim(),
      );
    },
    [run],
  );

  const askVoice = useCallback(
    (recording: Blob, seconds: number): void => {
      run(
        (ids) => askWith('', { kind: 'voice', recording, seconds }, ids),
        (heard) => `🎤 ${heard ?? labels.assistant.voiceMessage}`,
      );
    },
    [run],
  );

  const close = useCallback((): void => {
    setAnswer(null);
    setError(null);
    setAwaiting(null);
  }, []);

  const working = awaiting !== null;
  return { sending: sending || working, working, answer, error, ask, askVoice, close };
}
