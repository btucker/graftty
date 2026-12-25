import { parseWorktreePanes, type WorktreePanes } from '../paneTypes';
import { hostLabel } from '../worktree/hosts';
import { usePolledJSON } from './usePolledJSON';

export interface RepoGroup {
  /** One project on one host. */
  key: string;
  repoDisplayName: string;
  /** The host's name, unless the project is on this Mac or already carries that name. */
  host: string | null;
  /** The rows come from several hosts, so each one on another host names it. */
  namesHosts?: boolean;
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

const parse = (json: unknown) => {
  const worktrees = parseWorktreePanes(json);
  return { groups: groupByRepo(worktrees), worktrees };
};

export function useWorktreePanes(pollMs = 2000): WorktreePanesState {
  const state = usePolledJSON('/worktrees/panes', parse, pollMs, FEATURES);
  return state.kind === 'ready' ? { kind: 'ready', ...state.value } : state;
}
