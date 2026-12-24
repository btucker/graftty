import { useEffect, useMemo, useState } from 'react';
import { collectionsOf, listPreviews, type PreviewCollection } from './previews';

/** A worktree's shared files, kept current while something shows them. Null until the first answer. */
export function usePreviews(worktreeID: string, pollMs = 3000): { collections: PreviewCollection[] | null; problem: string | null } {
  // Raw text, so an unchanged answer does not render again.
  const [listing, setListing] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  useEffect(() => {
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout>;
    const poll = async () => {
      try {
        const files = await listPreviews(worktreeID);
        if (cancelled) return;
        setListing(JSON.stringify(files));
        setProblem(null);
      } catch (error) {
        if (cancelled) return;
        setProblem(error instanceof Error ? error.message : String(error));
      }
      timer = setTimeout(() => void poll(), pollMs);
    };
    void poll();
    return () => { cancelled = true; clearTimeout(timer); };
  }, [worktreeID, pollMs]);
  const collections = useMemo(() => (listing === null ? null : collectionsOf(JSON.parse(listing))), [listing]);
  return { collections, problem: collections ? null : problem };
}
