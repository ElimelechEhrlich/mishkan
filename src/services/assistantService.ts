import { labels } from '../constants/labels';
import { callForReading, callMaxSeconds, isSoundFile, voiceForReading } from '../lib/audio';
import { splitAnswer } from '../lib/format';
import { blobFromBase64, shrinkForReading } from '../lib/image';
import type { AnswerLink } from '../lib/format';
import { supabase } from '../lib/supabase';

/** A photo or voice message sent with a turn, to open or hear again. */
export type TurnMedia = {
  readonly kind: 'image' | 'audio';
  /** Where to load it from; null when it could not be signed. */
  readonly url: string | null;
  /** How long a recording runs. */
  readonly seconds: number | null;
};

export type AssistantTurn = {
  readonly id: string;
  readonly role: 'user' | 'assistant';
  readonly text: string;
  /** Buttons to what the assistant did in this answer. */
  readonly links: readonly AnswerLink[];
  readonly media: TurnMedia | null;
  /** When the server kept it; null for a turn shown before the server has it. */
  readonly at: string | null;
};

/** What is kept of a photo or recording once uploaded, to send with the message. */
export type SentMedia = {
  readonly path: string;
  readonly seconds: number | null;
};

const mediaBucket = 'assistant-media';
const urlLifetimeSeconds = 3600;

function isMediaKind(value: unknown): value is TurnMedia['kind'] {
  return value === 'image' || value === 'audio';
}

/** The signed-in parent's id: their folder in the bucket, which only they can reach. */
async function ownFolder(): Promise<string> {
  const { data, error } = await supabase.auth.getSession();
  if (error !== null) {
    throw new Error(error.message);
  }
  if (data.session === null) {
    throw new Error('not signed in');
  }
  return data.session.user.id;
}

/** Keeps a photo or recording, to open or hear again in the conversation. */
export async function uploadMedia(file: Blob, seconds: number | null = null): Promise<SentMedia> {
  const extension = file.type.startsWith('image/')
    ? '.jpg'
    : file.type.includes('wav')
      ? '.wav'
      : file.type.includes('mp4')
        ? '.m4a'
        : file.type.includes('ogg')
          ? '.ogg'
          : '.webm';
  const path = `${await ownFolder()}/${crypto.randomUUID()}${extension}`;
  const uploaded = await supabase.storage
    .from(mediaBucket)
    .upload(path, file, file.type === '' ? {} : { contentType: file.type });
  if (uploaded.error !== null) {
    throw new Error(uploaded.error.message);
  }
  return { path, seconds };
}

function isRole(value: unknown): value is AssistantTurn['role'] {
  return value === 'user' || value === 'assistant';
}

type TurnRow = {
  readonly id: string;
  readonly role: string;
  readonly text: string;
  readonly media_path: string | null;
  readonly media_kind: string | null;
  readonly media_seconds: number | null;
  readonly created_at: string;
};

const turnColumns = 'id, role, text, media_path, media_kind, media_seconds, created_at';

/** Turns as the app shows them, oldest first as given, with their photos and recordings signed. */
async function toTurns(rows: readonly TurnRow[]): Promise<AssistantTurn[]> {
  const paths = rows.flatMap((row) => (row.media_path === null ? [] : [row.media_path]));
  const urls = new Map<string, string>();
  if (paths.length > 0) {
    const signed = await supabase.storage
      .from(mediaBucket)
      .createSignedUrls(paths, urlLifetimeSeconds);
    if (signed.error !== null) {
      throw new Error(signed.error.message);
    }
    for (const entry of signed.data) {
      const url: unknown = entry.signedUrl;
      if (entry.path !== null && typeof url === 'string' && url !== '') {
        urls.set(entry.path, url);
      }
    }
  }
  return rows.flatMap((row) => {
    if (!isRole(row.role)) {
      return [];
    }
    const media: TurnMedia | null =
      row.media_path !== null && isMediaKind(row.media_kind)
        ? {
            kind: row.media_kind,
            url: urls.get(row.media_path) ?? null,
            seconds: row.media_seconds,
          }
        : null;
    return [
      row.role === 'assistant'
        ? { id: row.id, role: row.role, ...splitAnswer(row.text), media, at: row.created_at }
        : { id: row.id, role: row.role, text: row.text, links: [], media, at: row.created_at },
    ];
  });
}

/** The parent's own conversation with the assistant: its last 200 turns, oldest first. */
export async function listConversation(): Promise<AssistantTurn[]> {
  const { data, error } = await supabase
    .from('assistant_messages')
    .select(turnColumns)
    .order('created_at', { ascending: false })
    .limit(200);
  if (error !== null) {
    throw new Error(error.message);
  }
  return toTurns(data.toReversed());
}

/** One turn, by the id the app gave it; null while the server has not written it. */
export async function getTurn(id: string): Promise<AssistantTurn | null> {
  const { data, error } = await supabase
    .from('assistant_messages')
    .select(turnColumns)
    .eq('id', id)
    .maybeSingle();
  if (error !== null) {
    throw new Error(error.message);
  }
  return data === null ? null : ((await toTurns([data]))[0] ?? null);
}

/** The latest turn's id and side, to see cheaply whether an answer came. */
export async function newestTurn(): Promise<{
  readonly id: string;
  readonly role: AssistantTurn['role'];
} | null> {
  const { data, error } = await supabase
    .from('assistant_messages')
    .select('id, role')
    .order('created_at', { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error !== null) {
    throw new Error(error.message);
  }
  return data !== null && isRole(data.role) ? { id: data.id, role: data.role } : null;
}

/** Takes back a message that never got an answer, to send it again. */
export async function forgetTurn(id: string): Promise<void> {
  const { error } = await supabase.from('assistant_messages').delete().eq('id', id);
  if (error !== null) {
    throw new Error(error.message);
  }
}

export class AssistantNotEnabled extends Error {}

/** The ids a message and its answer are kept under, given by the app. */
export type TurnIds = { readonly turnId: string; readonly replyId: string };

export function newTurnIds(): TurnIds {
  return { turnId: crypto.randomUUID(), replyId: crypto.randomUUID() };
}

/**
 * What sending a message came to: received, to be answered in the background (the answer
 * is written to the conversation under the reply id), or answered at once (a reply that is
 * not kept, such as the day's limit, or a server from before).
 */
export type Asked =
  | { readonly accepted: true }
  | {
      readonly accepted: false;
      readonly reply: string;
      readonly links: readonly AnswerLink[];
      readonly changed: boolean;
      /** What the assistant heard in a voice message, in short. */
      readonly heard: string | null;
    };

/** What the function said went wrong, when its answer says (`{ error }`). */
async function refusalOf(response: unknown): Promise<string | null> {
  if (!(response instanceof Response)) {
    return null;
  }
  try {
    const body: unknown = await response.json();
    const said: unknown =
      typeof body === 'object' && body !== null ? Reflect.get(body, 'error') : null;
    return typeof said === 'string' && said !== '' ? said : null;
  } catch {
    return null;
  }
}

/**
 * Sends a message; the assistant answers, and may have added items on the way (`changed`).
 * The server keeps both turns in the conversation.
 */
export async function askAssistant(
  message: string,
  /** A photo to read, as base64 JPEG. */
  image: string | null = null,
  /** A voice message, as base64 WAV. */
  audio: string | null = null,
  /** The photo or recording, kept to open or hear again. */
  media: SentMedia | null = null,
  /** The recording kept is a call, for the assistant to hear from where it is kept. */
  call = false,
  /** The ids the server keeps the message and its answer under, answering in the background. */
  ids: TurnIds | null = null,
): Promise<Asked> {
  const answer: { readonly data: unknown; readonly error: unknown } =
    await supabase.functions.invoke('assistant', {
      body: {
        message,
        ...(image === null ? {} : { image }),
        ...(audio === null ? {} : { audio }),
        ...(media === null ? {} : { media_path: media.path, media_seconds: media.seconds }),
        ...(call ? { call: true } : {}),
        ...(ids === null ? {} : { background: true, turn_id: ids.turnId, reply_id: ids.replyId }),
      },
    });
  const { data, error } = answer;
  if (error !== null) {
    const errorText = error instanceof Error ? error.message : 'request failed';
    // The function's own refusal comes with its status on the error's response.
    const context: unknown = typeof error === 'object' ? Reflect.get(error, 'context') : undefined;
    const status: unknown =
      typeof context === 'object' && context !== null ? Reflect.get(context, 'status') : null;
    if (status === 403) {
      throw new AssistantNotEnabled(errorText);
    }
    throw new Error((await refusalOf(context)) ?? errorText);
  }
  if (typeof data !== 'object' || data === null) {
    throw new Error('no answer');
  }
  if (Reflect.get(data, 'accepted') === true) {
    return { accepted: true };
  }
  const reply: unknown = Reflect.get(data, 'reply');
  const changed: unknown = Reflect.get(data, 'changed');
  const heard: unknown = Reflect.get(data, 'heard');
  if (typeof reply !== 'string') {
    throw new Error('no answer');
  }
  const parsed = splitAnswer(reply);
  return {
    accepted: false,
    reply: parsed.text,
    links: parsed.links,
    changed: changed === true,
    heard: typeof heard === 'string' && heard !== '' ? heard : null,
  };
}

/** What goes with a message: a photo to read, or a voice message to hear. */
export type Attachment =
  | { readonly kind: 'photo'; readonly file: File }
  | { readonly kind: 'voice'; readonly recording: Blob; readonly seconds: number }
  /** A recorded call, with the parent's words to complete what it says. */
  | { readonly kind: 'call'; readonly file: File };

/** A file chosen to attach: a recorded call when it is sound, a photo otherwise. */
export function attachmentOf(file: File | null): Attachment | null {
  if (file === null) {
    return null;
  }
  return isSoundFile(file) ? { kind: 'call', file } : { kind: 'photo', file };
}

/**
 * Sends a message with what is attached: the photo made small, or the recording as WAV, for
 * the assistant; and kept as it is (the small photo, the recording) to open or hear again.
 */
export async function askWith(
  message: string,
  attachment: Attachment | null,
  ids: TurnIds,
): Promise<Asked> {
  if (attachment === null) {
    return askAssistant(message, null, null, null, false, ids);
  }
  if (attachment.kind === 'photo') {
    const image = await shrinkForReading(attachment.file);
    const media = await uploadMedia(blobFromBase64(image, 'image/jpeg'));
    return askAssistant(message, image, null, media, false, ids);
  }
  if (attachment.kind === 'call') {
    // Too long to send in the message: kept first, and heard from there.
    const call = await callForReading(attachment.file).catch(() => {
      throw new Error(labels.assistant.callUnreadable);
    });
    const media = await uploadMedia(new Blob([call.wav], { type: 'audio/wav' }), call.seconds);
    return askAssistant(
      call.cut ? `${message}\n${labels.assistant.callCut(callMaxSeconds / 60)}`.trim() : message,
      null,
      null,
      media,
      true,
      ids,
    );
  }
  const [audio, media] = await Promise.all([
    voiceForReading(attachment.recording),
    uploadMedia(attachment.recording, Math.round(attachment.seconds * 10) / 10),
  ]);
  return askAssistant(message, null, audio, media, false, ids);
}

/** Starts the conversation over, with every photo and recording kept in it. */
export async function clearConversation(): Promise<void> {
  const folder = await ownFolder();
  for (;;) {
    const listed = await supabase.storage.from(mediaBucket).list(folder, { limit: 100 });
    if (listed.error !== null) {
      throw new Error(listed.error.message);
    }
    if (listed.data.length === 0) {
      break;
    }
    const removed = await supabase.storage
      .from(mediaBucket)
      .remove(listed.data.map((file) => `${folder}/${file.name}`));
    if (removed.error !== null) {
      throw new Error(removed.error.message);
    }
  }
  const { error } = await supabase.from('assistant_messages').delete().not('id', 'is', null);
  if (error !== null) {
    throw new Error(error.message);
  }
}
