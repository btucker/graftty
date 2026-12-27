import { useCallback, useState } from 'react';
import type { DraftDocument, DraftImage } from './attachments';

/** What the composer holds, and why its last action did not go through. */
export interface Draft {
  text: string;
  images: DraftImage[];
  documents: DraftDocument[];
  problem: string | null;
  /** The terminal's unsent text that this draft started from. A send replaces only that text. */
  terminalBase?: string;
  /**
   * A send the host could not confirm. The conversation can still show that it arrived.
   * It came back as `text`, ahead of anything `typed` while it was on its way, with its own `files`.
   */
  unconfirmed?: { submissionID: string; text: string; typed: string; files: (DraftImage | DraftDocument)[] };
}

const EMPTY: Draft = { text: '', images: [], documents: [], problem: null };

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

/** An untouched composer takes the terminal's unsent text. An edited one keeps the person's. */
export function followTerminal(now: Draft, terminal: string): Partial<Draft> {
  if (now.text === (now.terminalBase ?? '') && now.images.length + now.documents.length === 0) return { text: terminal, terminalBase: terminal };
  // Nothing is left there that a send could replace.
  return terminal === '' ? { terminalBase: '' } : {};
}

/** Moves the terminal's unsent text into the composer, ahead of anything the person typed here. */
export function takeTerminal(now: Draft, terminal: string): Partial<Draft> {
  const typed = [now.terminalBase ?? '', terminal].includes(now.text) ? '' : now.text;
  return { text: [terminal, typed].filter(Boolean).join('\n\n'), terminalBase: terminal, problem: null };
}
