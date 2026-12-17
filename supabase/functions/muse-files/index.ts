// Muse files: attachments and entity pictures for a parent's personal agent (0063; MUSE_CONNECTOR.md).
//
// POST /functions/v1/muse-files
//   Authorization: Bearer <the parent's Muse token>
//   { "action": "get_attachment_url", "params": { "id": "..." } }
//   A write (with a 'full' token) also sends "client_request_id", here or inside params.
//
// Files live in Storage, which only the service role key opens without a parent's sign-in. So
// this function asks the database first, through `muse_files_call`, which checks the token
// (revoked, expired, scope, per-minute limits), the write rules (request id, 30 writes a minute,
// history) and what the parent may see, and makes every storage path itself. Only after a yes
// does this function use Storage: a signed URL for one file, a signed upload URL for one
// upload, a look at an uploaded picture. The key, the paths and the URLs are never logged, and
// paths never go into an answer (a signed URL carries one, as any Storage URL does).
//
// { "action": "purge" } needs no token: it removes what `muse_files_purge` says is due (uploads
// never completed, files let go 30 days ago), and nothing else. A cron job calls it hourly.
// Publish with "Verify JWT" off: the caller has a Muse token, not a login.

import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2.50.0';

const maxBodyBytes = 64 * 1024;
const callTimeoutMs = 15000;
/** How long a download URL works, in seconds. */
const downloadSeconds = 300;
/** How long Storage lets a signed upload URL work (fixed by Supabase), in seconds. */
const uploadUrlSeconds = 7200;

const tokenPattern = /^mishkan_[0-9a-f]{64}$/;
const publicActions = new Set([
  'get_attachment_url',
  'get_entity_picture_url',
  'create_attachment_upload',
  'complete_attachment_upload',
  'create_picture_upload',
  'complete_picture_upload',
  'delete_attachment',
  'delete_entity_picture',
]);

type Answer = {
  status: number;
  body: Record<string, unknown>;
  internal: Record<string, unknown> | null;
};

function reply(status: number, body: Record<string, unknown>, extra?: HeadersInit): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ...extra,
    },
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

async function readBody(request: Request): Promise<string | null> {
  const declared = Number(request.headers.get('content-length') ?? '0');
  if (declared > maxBodyBytes) {
    return null;
  }
  if (request.body === null) {
    return '';
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) {
      break;
    }
    size += value.byteLength;
    if (size > maxBodyBytes) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const whole = new Uint8Array(size);
  let at = 0;
  for (const chunk of chunks) {
    whole.set(chunk, at);
    at += chunk.byteLength;
  }
  return new TextDecoder().decode(whole);
}

function server(): SupabaseClient {
  return createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
    {
      auth: { persistSession: false, autoRefreshToken: false },
    },
  );
}

async function call(
  db: SupabaseClient,
  token: string,
  action: string,
  params: Record<string, unknown>,
): Promise<Answer | null> {
  const { data, error } = await db
    .rpc('muse_files_call', { p_token: token, p_action: action, p_params: params })
    .abortSignal(AbortSignal.timeout(callTimeoutMs));
  if (error !== null) {
    console.error('muse_files_call failed', error.code ?? '');
    return null;
  }
  if (!isRecord(data) || typeof data.status !== 'number' || !isRecord(data.body)) {
    console.error('muse_files_call answered in an unknown shape');
    return null;
  }
  return {
    status: data.status,
    body: data.body,
    internal: isRecord(data.internal) ? data.internal : null,
  };
}

function place(internal: Record<string, unknown> | null): { bucket: string; path: string } | null {
  if (
    internal === null ||
    typeof internal.bucket !== 'string' ||
    typeof internal.path !== 'string'
  ) {
    return null;
  }
  return { bucket: internal.bucket, path: internal.path };
}

function inSeconds(seconds: number): string {
  return new Date(Date.now() + seconds * 1000).toISOString();
}

/** A JPEG starts with FF D8 FF; the app only ever stores JPEG pictures. */
async function isJpeg(db: SupabaseClient, bucket: string, path: string): Promise<boolean | null> {
  const { data, error } = await db.storage.from(bucket).download(path);
  if (error !== null) {
    return null;
  }
  const head = new Uint8Array(await data.slice(0, 3).arrayBuffer());
  return head.length === 3 && head[0] === 0xff && head[1] === 0xd8 && head[2] === 0xff;
}

async function purge(db: SupabaseClient): Promise<Response> {
  const { data, error } = await db.rpc('muse_files_purge');
  if (error !== null || !Array.isArray(data)) {
    console.error('muse_files_purge failed', error?.code ?? '');
    return reply(500, { error: 'server_error' });
  }
  const byBucket = new Map<string, string[]>();
  for (const row of data) {
    if (isRecord(row) && typeof row.bucket === 'string' && typeof row.path === 'string') {
      byBucket.set(row.bucket, [...(byBucket.get(row.bucket) ?? []), row.path]);
    }
  }
  let removed = 0;
  for (const [bucket, paths] of byBucket) {
    const { error: removeError } = await db.storage.from(bucket).remove(paths);
    if (removeError === null) {
      removed += paths.length;
    } else {
      console.error('purge: remove failed', bucket, paths.length);
    }
  }
  return reply(200, { removed });
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method !== 'POST') {
    return reply(405, { error: 'method_not_allowed' }, { Allow: 'POST' });
  }
  const text = await readBody(request);
  if (text === null) {
    return reply(413, { error: 'request_too_large', max_bytes: maxBodyBytes });
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return reply(400, { error: 'invalid_json' });
  }
  if (!isRecord(parsed)) {
    return reply(400, { error: 'invalid_request', message: 'the body must be a JSON object' });
  }
  const { action, params, client_request_id: requestId } = parsed;
  if (action === 'purge' && Object.keys(parsed).length === 1) {
    return purge(server());
  }

  const header = request.headers.get('authorization') ?? '';
  const token = header.startsWith('Bearer ') ? header.slice('Bearer '.length).trim() : '';
  if (!tokenPattern.test(token)) {
    return reply(401, { error: 'invalid_token' }, { 'WWW-Authenticate': 'Bearer' });
  }
  if (
    Object.keys(parsed).some(
      (key) => key !== 'action' && key !== 'params' && key !== 'client_request_id',
    )
  ) {
    return reply(400, {
      error: 'invalid_request',
      message: 'only action, params and client_request_id are read',
    });
  }
  if (typeof action !== 'string' || action.length === 0 || action.length > 40) {
    return reply(400, { error: 'invalid_request', message: 'action must be a short string' });
  }
  if (params !== undefined && !isRecord(params)) {
    return reply(400, { error: 'invalid_params', message: 'params must be an object' });
  }
  if (requestId !== undefined && typeof requestId !== 'string') {
    return reply(400, { error: 'invalid_request', message: 'client_request_id must be a string' });
  }
  if (!publicActions.has(action)) {
    return reply(400, { error: 'unknown_action', actions: [...publicActions] });
  }
  const sent: Record<string, unknown> = {
    ...(params ?? {}),
    ...(requestId === undefined ? {} : { client_request_id: requestId }),
  };
  const db = server();

  // A picture must be a JPEG, as the app makes it: looked at before the database completes it.
  if (action === 'complete_picture_upload' && typeof sent.upload_id === 'string') {
    const target = await call(db, token, 'upload_target', { upload_id: sent.upload_id });
    const where = target?.status === 200 ? place(target.internal) : null;
    if (where !== null && target?.internal?.kind === 'picture') {
      const jpeg = await isJpeg(db, where.bucket, where.path);
      if (jpeg === false) {
        return reply(400, { error: 'rejected', message: 'the uploaded picture is not a JPEG' });
      }
    }
  }

  const answer = await call(db, token, action, sent);
  if (answer === null) {
    return reply(500, { error: 'server_error' });
  }
  const headers: Record<string, string> = {};
  if (answer.status === 401) {
    headers['WWW-Authenticate'] = 'Bearer';
  }
  if (answer.status === 429 && typeof answer.body.retry_after === 'number') {
    headers['Retry-After'] = String(answer.body.retry_after);
  }
  if (answer.status !== 200) {
    return reply(answer.status, answer.body, headers);
  }
  const body = answer.body;
  const data = isRecord(body.data) ? body.data : {};

  if (action === 'get_attachment_url' || action === 'get_entity_picture_url') {
    const where = place(answer.internal);
    if (where === null) {
      return reply(500, { error: 'server_error' });
    }
    const name = typeof data.file_name === 'string' ? data.file_name : undefined;
    const { data: signed, error } = await db.storage
      .from(where.bucket)
      .createSignedUrl(
        where.path,
        downloadSeconds,
        name === undefined ? undefined : { download: name },
      );
    if (error !== null) {
      console.error('signed url failed');
      return reply(404, { error: 'not_found' });
    }
    return reply(200, {
      ...body,
      data: {
        ...data,
        url: signed.signedUrl,
        expires_in_seconds: downloadSeconds,
        expires_at: inSeconds(downloadSeconds),
      },
    });
  }

  if (
    (action === 'create_attachment_upload' || action === 'create_picture_upload') &&
    typeof data.upload_id === 'string'
  ) {
    const target = await call(db, token, 'upload_target', { upload_id: data.upload_id });
    const where = target?.status === 200 ? place(target.internal) : null;
    if (where === null) {
      // Already completed or discarded (a repeated request): nothing more to upload.
      return reply(200, body);
    }
    const { data: signed, error } = await db.storage
      .from(where.bucket)
      .createSignedUploadUrl(where.path);
    if (error !== null) {
      console.error('signed upload url failed');
      return reply(500, { error: 'server_error' });
    }
    const type =
      typeof target?.internal?.content_type === 'string'
        ? target.internal.content_type
        : 'application/octet-stream';
    return reply(200, {
      ...body,
      data: {
        ...data,
        upload: {
          method: 'PUT',
          url: signed.signedUrl,
          headers: { 'Content-Type': type },
          body: 'the file bytes, as they are',
          expires_in_seconds: uploadUrlSeconds,
        },
      },
    });
  }

  return reply(200, body);
});
