import { useEffect, useState } from 'react';
import { worktreeCommand, type WorktreeDetail } from '../host';
import type { WorktreePanes } from '../paneTypes';

const RETRY_MS = 10_000;

/** A worktree with its history and results. Another Mac's rows leave them out, so they are asked for when shown. */
export function useDetail(worktree: WorktreePanes): WorktreePanes {
  const { path } = worktree;
  const revision = worktree.sidebar?.detailRevision;
  const [loaded, setLoaded] = useState<{ path: string; detail: WorktreeDetail } | null>(null);
  useEffect(() => {
    if (!revision) return;
    let current = true;
    let retry: ReturnType<typeof setTimeout> | undefined;
    const load = () => {
      worktreeCommand({ type: 'worktree_detail', worktreeID: path }).then((reply) => {
        const detail = reply.detailResult?.detail;
        if (current && detail) setLoaded({ path, detail });
      }).catch(() => { if (current) retry = setTimeout(load, RETRY_MS); }); // The host may be away.
    };
    load();
    return () => { current = false; clearTimeout(retry); };
  }, [path, revision]);
  return revision && loaded?.path === path ? withDetail(worktree, loaded.detail) : worktree;
}

function withDetail(worktree: WorktreePanes, detail: WorktreeDetail): WorktreePanes {
  const { sidebar, agents } = worktree;
  const brief = sidebar?.brief;
  return {
    ...worktree,
    sidebar: sidebar && {
      ...sidebar,
      history: sidebar.history ?? detail.history,
      brief: brief && {
        ...brief,
        history: brief.history?.length ? brief.history : detail.briefHistory ?? [],
        purposeChanges: brief.purposeChanges ?? detail.briefPurposeChanges,
      },
    },
    agents: agents?.map((agent) => {
      const more = detail.agents?.find(({ id }) => id === agent.id);
      return more ? { ...agent, result: agent.result ?? more.result, milestones: agent.milestones ?? more.milestones, launchSource: agent.launchSource ?? more.launchSource } : agent;
    }),
  };
}
