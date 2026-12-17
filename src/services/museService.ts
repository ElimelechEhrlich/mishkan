import { supabase } from '../lib/supabase';
import type { MuseScope, MuseToken } from '../lib/museTokens';

/** A token just made: its value is here once, and is never read again. */
export type NewMuseToken = {
  readonly id: string;
  readonly token: string;
  readonly expiresAt: string;
};

/** The signed-in parent's tokens, without their value or hash. */
export async function listMuseTokens(): Promise<MuseToken[]> {
  const { data, error } = await supabase.rpc('my_muse_tokens');
  if (error !== null) {
    throw new Error(error.message);
  }
  return data.map((row) => ({
    id: row.id,
    name: row.name,
    scope: row.scope,
    createdAt: row.created_at,
    expiresAt: row.expires_at,
    lastUsedAt: row.last_used_at,
    revokedAt: row.revoked_at,
  }));
}

export async function createMuseToken(
  name: string,
  days: number,
  scope: MuseScope,
): Promise<NewMuseToken> {
  const { data, error } = await supabase.rpc('create_muse_token', {
    p_name: name,
    p_days: days,
    p_scope: scope,
  });
  if (error !== null) {
    throw new Error(error.message);
  }
  const row = data.at(0);
  if (row === undefined) {
    throw new Error('no token was made');
  }
  return { id: row.id, token: row.token, expiresAt: row.expires_at };
}

export async function revokeMuseToken(id: string): Promise<void> {
  const { error } = await supabase.rpc('revoke_muse_token', { p_id: id });
  if (error !== null) {
    throw new Error(error.message);
  }
}
