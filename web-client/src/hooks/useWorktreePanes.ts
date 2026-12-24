import { useEffect, useRef, useState } from 'react';
import { parseWorktreePanes, type WorktreePanes } from '../paneTypes';
import { hostLabel } from '../worktree/hosts';

export interface RepoGroup {
  /** One project on one host. */
  key: string;
  repoDisplayName: string;
  /** The host's name, unless the project is on this Mac or already carries that name. */
  host: string | null;
  worktrees: WorktreePanes[];
}

export type WorktreePanesState =
  | { kind: 'loading' }
  | { kind: 'error'; message: string }
  | { kind: 'ready'; groups: RepoGroup[]; worktrees: WorktreePanes[] };

export function groupByRepo(worktrees: WorktreePanes[]): RepoGroup[] {
  const groups = new Map<string, RepoGroup>();
  for (const wt of worktrees) {
    const key = JSON.stringify([wt.origin?.deviceID.value ?? null, wt.sidebar?.projectID ?? wt.repositoryID ?? wt.repoDisplayName]);
    const host = hostLabel(wt);
    const group = groups.get(key)
      ?? { key, repoDisplayName: wt.repoDisplayName, host: host === wt.repoDisplayName ? null : host, worktrees: [] };
    group.worktrees.push(wt);
    groups.set(key, group);
  }
  return [...groups.values()];
}

/** `RemoteWorktreeFeatures.webSidebar`: also send worktrees on connected Macs and cloud agents. */
const FEATURES = { 'X-Graftty-Features': 'web-sidebar-v1' };

export function useWorktreePanes(pollMs = 2000): WorktreePanesState {
  const [state, setState] = useState<WorktreePanesState>({ kind: 'loading' });
  const haveDataRef = useRef(false);
  const lastRawRef = useRef<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    const poll = async () => {
      try {
        const res = await fetch('/worktrees/panes', { credentials: 'same-origin', headers: FEATURES });
        if (!res.ok) throw new Error(`/worktrees/panes → ${res.status}`);
        const json = await res.json();
        if (cancelled) return;
        const raw = JSON.stringify(json);
        haveDataRef.current = true;
        if (raw === lastRawRef.current) return;      // unchanged — skip re-render
        lastRawRef.current = raw;
        const worktrees = parseWorktreePanes(json);
        setState({ kind: 'ready', groups: groupByRepo(worktrees), worktrees });
      } catch (err) {
        if (cancelled || haveDataRef.current) return; // keep last-good data
        setState({ kind: 'error', message: err instanceof Error ? err.message : String(err) });
      }
    };
    void poll();
    const timer = setInterval(poll, pollMs);
    return () => { cancelled = true; clearInterval(timer); };
  }, [pollMs]);

  return state;
}
