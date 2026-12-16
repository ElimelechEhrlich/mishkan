import { useCallback, useEffect, useState } from 'react';
import { labels } from '../constants/labels';
import { toMessage, withTimeout } from '../lib/errors';
import { announceItemsChanged } from '../lib/itemChanges';
import {
  AssistantNotEnabled,
  askWith,
  attachmentOf,
  clearConversation,
  forgetTurn,
  listConversation,
  newTurnIds,
  newestTurn,
} from '../services/assistantService';
import type { AssistantTurn, Attachment, TurnIds } from '../services/assistantService';

export type UseAssistant = {
  readonly turns: readonly AssistantTurn[];
  readonly loaded: boolean;
  /** Waiting for the answer. */
  readonly sending: boolean;
  /** The answer is being worked out on the server: leaving the screen does not stop it. */
  readonly working: boolean;
  /** A message, with a photo or a recorded call attached. */
  readonly send: (message: string, file?: File | null) => void;
  /** Sends a voice message; its bubble shows what the assistant heard. */
  readonly sendVoice: (recording: Blob, seconds: number) => void;
  /** Sends again the message that got no answer; null when there is none. */
  readonly retry: (() => void) | null;
  readonly clear: () => void;
  readonly error: string | null;
};

/** How long sending may take: the photo or recording kept, and the message received. */
const receiveMs = 60000;
/** How long an answer may be waited for once received; the server always answers before. */
export const answerWaitMs = 180000;
/** How often the conversation is checked for the answer, while the app is on screen. */
export const answerPollMs = 2000;

/** A message that got no answer, kept to send again. */
type Failed = {
  readonly message: string;
  readonly attachment: Attachment | null;
  readonly turnId: string;
  /**
   * The same ids when it may have been received after all (sent again, the server knows it
   * and does not answer twice); null when it was received and never answered (taken back
   * and sent anew).
   */
  readonly ids: TurnIds | null;
};

/** The turn that waits for an answer: the last one, when it is the parent's and recent. */
function waitingTurn(turns: readonly AssistantTurn[]): AssistantTurn | null {
  const last = turns.at(-1);
  return last !== undefined && last.role === 'user' ? last : null;
}

/** The parent's conversation with the assistant. */
export function useAssistant(): UseAssistant {
  const [turns, setTurns] = useState<readonly AssistantTurn[] | null>(null);
  /** Sending: the photo or recording being kept, and the message being received. */
  const [sending, setSending] = useState(false);
  /** Received; the answer is awaited from then on (a time in ms), or not awaited (null). */
  const [awaitingSince, setAwaitingSince] = useState<number | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [failed, setFailed] = useState<Failed | null>(null);

  /**
   * Reads the conversation again. A message of the parent's that is still the last one waits
   * for its answer while it is recent (the server is still at it, even if the app was left);
   * an older one never got one, and can be sent again.
   */
  const reload = useCallback(async (): Promise<void> => {
    const loaded = await listConversation();
    setTurns(loaded);
    const waiting = waitingTurn(loaded);
    if (waiting === null || waiting.at === null) {
      setAwaitingSince(null);
      return;
    }
    const since = Date.parse(waiting.at);
    if (Date.now() - since < answerWaitMs) {
      setAwaitingSince(since);
      return;
    }
    setAwaitingSince(null);
    setError(labels.assistant.noAnswer);
    // Sent again only when it is words alone: a photo or recording is not here to send.
    setFailed(
      waiting.media === null
        ? { message: waiting.text, attachment: null, turnId: waiting.id, ids: null }
        : null,
    );
  }, []);

  useEffect(() => {
    let active = true;
    reload().catch((caught: unknown) => {
      if (active) {
        setTurns([]);
        setError(toMessage(caught));
      }
    });
    return (): void => {
      active = false;
    };
  }, [reload]);

  // While an answer is awaited, the conversation is checked every couple of seconds (only
  // while the app is on screen, and at once when it comes back to it). Once the answer is
  // written, the conversation is read again, and the lists too, for what it added.
  useEffect(() => {
    if (awaitingSince === null) {
      return;
    }
    let active = true;
    let checking = false;
    const check = (): void => {
      if (checking || document.visibilityState !== 'visible') {
        return;
      }
      checking = true;
      newestTurn()
        .then(async (newest) => {
          if (!active) {
            return;
          }
          if (newest?.role === 'assistant') {
            await reload();
            announceItemsChanged();
            return;
          }
          if (Date.now() - awaitingSince >= answerWaitMs) {
            await reload();
          }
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
  }, [awaitingSince, reload]);

  const deliver = useCallback(
    (message: string, attachment: Attachment | null, given: TurnIds | null = null): void => {
      const trimmed = message.trim();
      if (trimmed === '' && attachment === null) {
        return;
      }
      const ids = given ?? newTurnIds();
      const voice = attachment?.kind === 'voice';
      const call = attachment?.kind === 'call';
      const voiceLine = (heard: string | null): string =>
        `🎤 ${heard ?? labels.assistant.voiceMessage}`;
      const callLine = (heard: string | null): string =>
        [`📞 ${heard ?? labels.assistant.callMessage}`, trimmed]
          .filter((part) => part !== '')
          .join('\n');
      setError(null);
      setFailed(null);
      setSending(true);
      setTurns((current) => [
        ...(current ?? []).filter((turn) => turn.id !== ids.turnId),
        {
          id: ids.turnId,
          role: 'user',
          text: voice
            ? voiceLine(null)
            : call
              ? callLine(null)
              : attachment === null
                ? trimmed
                : `📷 ${trimmed}`.trim(),
          links: [],
          at: null,
          media:
            attachment === null
              ? null
              : attachment.kind === 'photo'
                ? { kind: 'image', url: URL.createObjectURL(attachment.file), seconds: null }
                : attachment.kind === 'call'
                  ? { kind: 'audio', url: URL.createObjectURL(attachment.file), seconds: null }
                  : {
                      kind: 'audio',
                      url: URL.createObjectURL(attachment.recording),
                      seconds: attachment.seconds,
                    },
        },
      ]);
      withTimeout(askWith(trimmed, attachment, ids), receiveMs)
        .then((asked) => {
          if (asked.accepted) {
            // Received: the answer is worked out on the server and found in the conversation.
            setAwaitingSince(Date.now());
            return;
          }
          const { reply, links, changed, heard } = asked;
          setTurns((current) => [
            ...(current ?? []).map((turn) =>
              turn.id !== ids.turnId
                ? turn
                : voice
                  ? { ...turn, text: voiceLine(heard) }
                  : call
                    ? { ...turn, text: callLine(heard) }
                    : turn,
            ),
            { id: ids.replyId, role: 'assistant', text: reply, links, media: null, at: null },
          ]);
          if (changed) {
            announceItemsChanged();
          }
        })
        .catch((caught: unknown) => {
          if (!(caught instanceof AssistantNotEnabled)) {
            // Sent again under the same ids: if it was received after all, it is not
            // answered twice.
            setFailed({ message: trimmed, attachment, turnId: ids.turnId, ids });
          }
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

  const send = useCallback(
    (message: string, file: File | null = null): void => {
      deliver(message, attachmentOf(file));
    },
    [deliver],
  );

  const sendVoice = useCallback(
    (recording: Blob, seconds: number): void => {
      deliver('', { kind: 'voice', recording, seconds });
    },
    [deliver],
  );

  const working = awaitingSince !== null;

  const retry =
    failed === null || sending || working
      ? null
      : (): void => {
          setTurns((current) => (current ?? []).filter((turn) => turn.id !== failed.turnId));
          if (failed.ids !== null) {
            deliver(failed.message, failed.attachment, failed.ids);
            return;
          }
          // Received and never answered: taken back, and sent as a new message.
          forgetTurn(failed.turnId)
            .then(() => {
              deliver(failed.message, failed.attachment);
            })
            .catch((caught: unknown) => {
              setError(toMessage(caught));
            });
        };

  const clear = useCallback((): void => {
    clearConversation()
      .then(() => {
        setTurns([]);
        setFailed(null);
        setError(null);
        setAwaitingSince(null);
      })
      .catch((caught: unknown) => {
        setError(toMessage(caught));
      });
  }, []);

  return {
    turns: turns ?? [],
    loaded: turns !== null,
    sending: sending || working,
    working,
    send,
    sendVoice,
    retry,
    clear,
    error,
  };
}
