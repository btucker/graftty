import type { RepoGroup } from '../hooks/useWorktreePanes';
import type { WorktreePanes } from '../paneTypes';
import { hostLabel } from './hosts';
import { busyAgents, waitsForPerson } from './status';

/** `WebProject` on the host (WEB-14.1). */
export interface WebProject {
  id: string;
  name: string;
  initials: string;
  accentHex?: string;
  colorIndex: number;
  icon?: { repositoryID: string; revision: string };
  /** The `projectID` values of the rows that belong to this project. */
  memberIDs: string[];
  isOnSeveralHosts: boolean;
  status?: string;
}

/** `SidebarProjection.projectID` on the host. */
export const projectIDOf = (wt: WorktreePanes): string =>
  wt.sidebar?.projectID ?? `${wt.origin?.deviceID.value ?? 'connected'}:${wt.repositoryID ?? wt.repoDisplayName}`;

const GRAY = 4;

/** The host's projects, followed by any it has not listed yet, so that every worktree stays reachable. */
export function withUnlisted(projects: WebProject[], worktrees: WorktreePanes[]): WebProject[] {
  const listed = new Set(projects.flatMap((project) => project.memberIDs));
  const missing = new Map<string, WebProject>();
  for (const wt of worktrees) {
    const id = projectIDOf(wt);
    if (listed.has(id) || missing.has(id)) continue;
    const name = wt.repoDisplayName;
    missing.set(id, { id, name, initials: name.slice(0, 2).toUpperCase(), colorIndex: GRAY, memberIDs: [id], isOnSeveralHosts: false });
  }
  return missing.size > 0 ? [...projects, ...missing.values()] : projects;
}

export const worktreesIn = (project: WebProject, worktrees: WorktreePanes[]) =>
  worktrees.filter((wt) => project.memberIDs.includes(projectIDOf(wt)));

export function groupOf(project: WebProject, worktrees: WorktreePanes[]): RepoGroup {
  const rows = worktreesIn(project, worktrees);
  const host = project.isOnSeveralHosts || rows.length === 0 ? null : hostLabel(rows[0]);
  return { key: project.id, repoDisplayName: project.name, host: host === project.name ? null : host,
    namesHosts: project.isOnSeveralHosts, worktrees: rows };
}

/** The numbers on a project: worktrees waiting for the person, and agents working. */
export const countsOf = (worktrees: WorktreePanes[]) => ({
  waiting: worktrees.filter(waitsForPerson).length,
  working: worktrees.reduce((sum, wt) => sum + busyAgents(wt), 0),
});
