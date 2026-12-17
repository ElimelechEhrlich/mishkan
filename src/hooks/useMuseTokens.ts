import { useCallback, useEffect, useState } from 'react';
import { toMessage, withTimeout } from '../lib/errors';
import type { MuseScope, MuseToken } from '../lib/museTokens';
import { createMuseToken, listMuseTokens, revokeMuseToken } from '../services/museService';
import type { NewMuseToken } from '../services/museService';

export type UseMuseTokens = {
  readonly tokens: readonly MuseToken[];
  readonly loading: boolean;
  readonly busy: boolean;
  readonly error: string | null;
  /** The token just made, shown once until it is put away. */
  readonly created: NewMuseToken | null;
  readonly create: (name: string, days: number, scope: MuseScope) => void;
  readonly revoke: (id: string) => void;
  /** Forgets the token just made; it cannot be shown again. */
  readonly putAway: () => void;
  /** Reads the tokens again, to see whether Muse has used one yet. */
  readonly check: () => void;
  readonly checking: boolean;
};

/** The signed-in parent's tokens for Muse, their personal agent. */
export function useMuseTokens(): UseMuseTokens {
  const [tokens, setTokens] = useState<readonly MuseToken[]>([]);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [created, setCreated] = useState<NewMuseToken | null>(null);
  const [checking, setChecking] = useState(false);

  const reload = useCallback(async (): Promise<void> => {
    try {
      setTokens(await listMuseTokens());
    } catch (caught: unknown) {
      setError(toMessage(caught));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void reload();
  }, [reload]);

  const create = useCallback(
    (name: string, days: number, scope: MuseScope): void => {
      setBusy(true);
      setError(null);
      withTimeout(createMuseToken(name, days, scope))
        .then(async (made) => {
          setCreated(made);
          await reload();
        })
        .catch((caught: unknown) => {
          setError(toMessage(caught));
        })
        .finally(() => {
          setBusy(false);
        });
    },
    [reload],
  );

  const revoke = useCallback(
    (id: string): void => {
      setBusy(true);
      setError(null);
      withTimeout(revokeMuseToken(id))
        .then(async () => {
          setCreated((shown) => (shown?.id === id ? null : shown));
          await reload();
        })
        .catch((caught: unknown) => {
          setError(toMessage(caught));
        })
        .finally(() => {
          setBusy(false);
        });
    },
    [reload],
  );

  const putAway = useCallback((): void => {
    setCreated(null);
  }, []);

  const check = useCallback((): void => {
    setChecking(true);
    setError(null);
    void reload().finally(() => {
      setChecking(false);
    });
  }, [reload]);

  return { tokens, loading, busy, error, created, create, revoke, putAway, check, checking };
}
