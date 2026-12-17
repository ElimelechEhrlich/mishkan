// Muse: a door for a parent's personal agent (0059 read, 0060 full; MUSE_CONNECTOR.md).
//
// POST /functions/v1/muse
//   Authorization: Bearer <the parent's token from the settings>
//   { "action": "overview", "params": { ... } }
//   A write (with a 'full' token) also sends "client_request_id", here or inside params.
//
// The token is the only key. This function checks the request's shape and size and hands
// the token, untouched, to `muse_call` in the database, with the anon key. The database
// finds the parent and the household from the token, checks it (revoked, expired, scope,
// per-minute limits) and acts only on what that parent sees in the app. No service role key
// is used here. Publish with "Verify JWT" off: the caller has a Muse token, not a login.
//
// An `overview` answer also says which Muse package version is current (`muse_package`), read
// from the public manifest in the repository, so an older package knows to update itself. This
// is only a notice: nothing is pushed to anyone from here.

import { createClient } from 'npm:@supabase/supabase-js@2.50.0';

/** The most a request body may hold, in bytes (a batch of 50 writes fits). */
const maxBodyBytes = 64 * 1024;
/** How long the database may take, in milliseconds. */
const callTimeoutMs = 15000;

const tokenPattern = /^mishkan_[0-9a-f]{64}$/;

/** The package's manifest, public in the repository (muse-package/, see MUSE_CONNECTOR.md). */
const manifestUrl =
  'https://raw.githubusercontent.com/ElimelechEhrlich/mishkan/main/muse-package/manifest.json';
/** How long a version read from the manifest is reused, in milliseconds. */
const manifestCacheMs = 10 * 60 * 1000;
const manifestTimeoutMs = 2000;
const versionPattern = /^\d+\.\d+\.\d+$/;

let knownVersion: { version: string | null; at: number } = { version: null, at: 0 };

/** The latest package version, or null when the manifest cannot be read right now. */
async function latestPackageVersion(): Promise<string | null> {
  if (Date.now() - knownVersion.at < manifestCacheMs) {
    return knownVersion.version;
  }
  let version: string | null = null;
  try {
    const response = await fetch(manifestUrl, { signal: AbortSignal.timeout(manifestTimeoutMs) });
    if (response.ok) {
      const manifest: unknown = await response.json();
      if (typeof manifest === 'object' && manifest !== null && 'version' in manifest) {
        const value = manifest.version;
        version = typeof value === 'string' && versionPattern.test(value) ? value : null;
      }
    }
  } catch {
    console.error('muse package manifest could not be read');
  }
  knownVersion = { version, at: Date.now() };
  return version;
}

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

/** The body, read up to the limit; null when it is longer. */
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

/** The database's answer: a status and the body to send with it. */
function asAnswer(value: unknown): { status: number; body: Record<string, unknown> } | null {
  if (!isRecord(value)) {
    return null;
  }
  const { status, body } = value;
  if (typeof status !== 'number' || !isRecord(body)) {
    return null;
  }
  return { status, body };
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method !== 'POST') {
    return reply(405, { error: 'method_not_allowed' }, { Allow: 'POST' });
  }

  const header = request.headers.get('authorization') ?? '';
  const token = header.startsWith('Bearer ') ? header.slice('Bearer '.length).trim() : '';
  if (!tokenPattern.test(token)) {
    return reply(401, { error: 'invalid_token' }, { 'WWW-Authenticate': 'Bearer' });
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
  const extra = Object.keys(parsed).filter(
    (key) => key !== 'action' && key !== 'params' && key !== 'client_request_id',
  );
  if (typeof action !== 'string' || action.length === 0 || action.length > 40) {
    return reply(400, { error: 'invalid_request', message: 'action must be a short string' });
  }
  if (extra.length > 0) {
    return reply(400, {
      error: 'invalid_request',
      message: 'only action, params and client_request_id are read',
    });
  }
  if (params !== undefined && !isRecord(params)) {
    return reply(400, { error: 'invalid_params', message: 'params must be an object' });
  }
  if (requestId !== undefined && typeof requestId !== 'string') {
    return reply(400, { error: 'invalid_request', message: 'client_request_id must be a string' });
  }
  const sent = {
    ...(params ?? {}),
    ...(requestId === undefined ? {} : { client_request_id: requestId }),
  };

  const db = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_ANON_KEY') ?? '',
    { auth: { persistSession: false, autoRefreshToken: false } },
  );
  const { data, error } = await db
    .rpc('muse_call', { p_token: token, p_action: action, p_params: sent })
    .abortSignal(AbortSignal.timeout(callTimeoutMs));
  if (error !== null) {
    // The details stay in the log of the function, without the token or the request.
    console.error('muse_call failed', error.code ?? '', error.message);
    return reply(500, { error: 'server_error' });
  }
  const answer = asAnswer(data);
  if (answer === null) {
    console.error('muse_call answered in an unknown shape');
    return reply(500, { error: 'server_error' });
  }
  const headers: Record<string, string> = {};
  if (answer.status === 401) {
    headers['WWW-Authenticate'] = 'Bearer';
  }
  if (answer.status === 429 && typeof answer.body.retry_after === 'number') {
    headers['Retry-After'] = String(answer.body.retry_after);
  }
  if (action === 'overview' && answer.status === 200) {
    const latest = await latestPackageVersion();
    return reply(
      200,
      { ...answer.body, muse_package: { latest_version: latest, manifest_url: manifestUrl } },
      headers,
    );
  }
  return reply(answer.status, answer.body, headers);
});
