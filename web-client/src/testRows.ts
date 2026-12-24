import type { AgentSession, PaneLeaf, SidebarMetadata, WorktreePanes } from './paneTypes';

/** Row builders shared by tests. */
export const leaf = (sessionName: string, extra: Partial<PaneLeaf> = {}): PaneLeaf =>
  ({ kind: 'leaf', sessionName, title: sessionName, attentionText: null, isBusy: false, attentionSource: null, ...extra });
export const agent = (id: string, extra: Partial<AgentSession> = {}): AgentSession =>
  ({ id, name: id, provider: 'claude', status: 'running', sessionName: `s-${id}`, chatAvailable: true, ...extra });
export function row(name: string, extra: Partial<Omit<WorktreePanes, 'sidebar'>> & { sidebar?: Partial<SidebarMetadata> } = {}): WorktreePanes {
  const { sidebar, ...rest } = extra;
  return {
    path: `/r/${name}`, displayName: name, repoDisplayName: 'repo', repositoryID: '/r', displayBranch: name, state: 'running',
    isMainCheckout: false, prBadge: null, stats: null, attentionText: null, layout: leaf(`s-${name}`),
    sidebar: { id: `p:entry-${name}`, projectID: 'p', ...sidebar }, ...rest,
  };
}
