import { useCallback, useState } from 'react';
import type { DraftImage } from './images';

/** What the composer holds, and why its last action did not go through. */
export interface Draft { text: string; images: DraftImage[]; problem: string | null }

const EMPTY: Draft = { text: '', images: [], problem: null };

/** Unsent drafts for this visit, so switching to Terminal or another worktree does not lose one. */
export const drafts = new Map<string, Draft>();

export function useDraft(key: string): [Draft, (change: (now: Draft) => Partial<Draft>) => void] {
  const [draft, setDraft] = useState(() => drafts.get(key) ?? EMPTY);
  const update = useCallback((change: (now: Draft) => Partial<Draft>) => {
    // Start from the map: a send or a pasted image can finish after more typing, or after Chat closed.
    const now = drafts.get(key) ?? EMPTY;
    const next = { ...now, ...change(now) };
    drafts.set(key, next);
    setDraft(next);
  }, [key]);
  return [draft, update];
}
