import { useEffect, useState } from 'react';
import { worktreeCommand } from '../host';
import type { Checkpoint, WorktreePanes } from '../paneTypes';

const RETRY_MS = 10_000;

/** A worktree's history. Another Mac's rows leave it out, so it is asked for when shown. */
export function useHistory(worktree: WorktreePanes): Checkpoint[] {
  const { path } = worktree;
  const listed = worktree.sidebar?.brief?.history ?? [];
  const revision = listed.length === 0 ? worktree.sidebar?.detailRevision : undefined;
  const [loaded, setLoaded] = useState<{ path: string; history: Checkpoint[] } | null>(null);
  useEffect(() => {
    if (!revision) return;
    let current = true;
    let retry: ReturnType<typeof setTimeout> | undefined;
    const load = () => {
      worktreeCommand({ type: 'worktree_detail', worktreeID: path }).then((reply) => {
        const history = reply.detailResult?.detail?.briefHistory;
        if (current && history) setLoaded({ path, history });
      }).catch(() => { if (current) retry = setTimeout(load, RETRY_MS); }); // The host may be away.
    };
    load();
    return () => { current = false; clearTimeout(retry); };
  }, [path, revision]);
  return listed.length > 0 ? listed : loaded?.path === path ? loaded.history : [];
}
