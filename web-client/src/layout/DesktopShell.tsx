import { preferences } from '../preferences';
import { useEffect, useRef, useState } from 'react';
import { useLocation, useSearch, useNavigate } from '@tanstack/react-router';
import { Icon } from '../theme/Icon';
import { ProjectsContext } from './ProjectIcon';
import { ProjectRail } from './ProjectRail';
import { Sidebar } from './Sidebar';
import type { WorktreePanes } from '../paneTypes';
import { useProjects } from '../hooks/useProjects';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { hostLabel, isRemote } from '../worktree/hosts';
import { countsOf, groupOf, projectIDOf, withUnlisted, worktreesIn, type WebProject } from '../worktree/projects';
import { sectionsOf } from '../worktree/status';
import { Workspace } from '../worktree/Workspace';
import { acknowledgeOnOpen, useLeaveWorktree } from '../worktree/useLeaveWorktree';

const SELECTED_KEY = 'graftty.selected';
const BY_PROJECT_KEY = 'graftty.selectedByProject';

function lastSelected(): string | null {
  try { return preferences().getItem(SELECTED_KEY); } catch { return null; }
}

function lastSelectedByProject(): Record<string, string> {
  try { return (JSON.parse(preferences().getItem(BY_PROJECT_KEY) ?? '{}') ?? {}) as Record<string, string>; } catch { return {}; }
}

export function DesktopShell() {
  const { path: rawPath } = useSearch({ strict: false }) as { path?: string };
  const navigate = useNavigate();
  const { backgroundPath, openedPath } = useLocation().state;
  const state = useWorktreePanes();
  const groups = state.kind === 'ready' ? state.groups : [];
  const [selectedPath, setSelectedPath] = useState<string | null>(() =>
    rawPath ? decodeURIComponent(rawPath) : lastSelected()
  );
  const [focusedSession, setFocusedSession] = useState<string | null>(null);

  // A Mac that disconnects takes its rows with it. Falling back to another worktree then would
  // send what the person is typing to that one's terminal.
  const lastRemote = useRef<WorktreePanes | null>(null);
  const all = groups.flatMap((g) => g.worktrees);
  const find = (path: string | null | undefined) => all.find((w) => w.path === path);
  const kept = find(selectedPath) ?? find(lastRemote.current?.path);
  const away = kept ? null : lastRemote.current;
  // When the open worktree is deleted, another one in its project takes its place if there is one.
  const lastProject = useRef<WebProject | null>(null);
  const firstOf = (rows: WorktreePanes[]) => rows.find((w) => w.path !== backgroundPath && w.state === 'running')
    ?? rows.find((w) => w.path !== backgroundPath);
  const selected = kept ?? (away ? null
    : firstOf(lastProject.current ? worktreesIn(lastProject.current, all) : []) ?? firstOf(all) ?? null);
  useEffect(() => { if (selected) lastRemote.current = isRemote(selected) ? selected : null; });
  const shown = selected ?? away;
  useLeaveWorktree(selected);

  const projects = withUnlisted(useProjects(), all);
  const projectOf = (wt: WorktreePanes | null) => projects.find((p) => wt && p.memberIDs.includes(projectIDOf(wt)));
  useEffect(() => { if (selected) lastProject.current = projectOf(selected) ?? null; });
  // The column follows the open worktree, except for a project that has none to open.
  const [emptyProjectID, setEmptyProjectID] = useState<string | null>(null);
  const project = projects.find((p) => p.id === emptyProjectID) ?? projectOf(shown) ?? projects[0];

  const remember = (worktree: WorktreePanes | null | undefined) => {
    const owner = worktree && projectOf(worktree);
    if (!owner) return;
    try {
      preferences().setItem(BY_PROJECT_KEY, JSON.stringify({ ...lastSelectedByProject(), [owner.id]: worktree.path }));
    } catch { /* Private browsing: a project opens its first worktree. */ }
  };

  const select = (path: string, session: string | null) => {
    const worktree = find(path);
    if (worktree) acknowledgeOnOpen(worktree);
    remember(worktree);
    setEmptyProjectID(null);
    setSelectedPath(path);
    setFocusedSession(session);
    try { preferences().setItem(SELECTED_KEY, path); } catch { /* Private browsing: selection lasts for this visit. */ }
    // This choice is newer than a worktree that still waits to be listed, which must not replace it.
    if (openedPath) void navigate({ to: '/', replace: true });
  };

  const opened = find(openedPath)?.path;
  useEffect(() => {
    if (opened) select(opened, null);
  }, [opened]);

  const openProject = (next: WebProject) => {
    if (next.id === project?.id) return;
    remember(shown);
    const rows = worktreesIn(next, all);
    const { pinned, working, recent } = sectionsOf(rows);
    const target = rows.find((wt) => wt.path === lastSelectedByProject()[next.id])
      ?? [...pinned, ...working, ...recent].find((wt) => wt.state !== 'deleting');
    if (target) select(target.path, null);
    else setEmptyProjectID(next.id);
  };
  const addTo = project && worktreesIn(project, all).find((wt) => !isRemote(wt) && !wt.cloud)?.repositoryID;

  return (
    <ProjectsContext.Provider value={projects}><div className="desktop-shell">
      <ProjectRail projects={projects} selectedID={project?.id ?? null} onSelect={openProject}
                   counts={(p) => countsOf(worktreesIn(p, all))} />
      <div className="sidebar-column">
        <button type="button" className="sidebar-add-worktree" onClick={() => void navigate({
          to: '/new',
          state: { repoPath: addTo },
        })}><Icon name="plus" />Add worktree</button>
        {state.kind === 'error' ? <div className="form-problem" role="alert">{state.message}</div> : null}
        {state.kind === 'ready' ? <Sidebar
          groups={project ? [groupOf(project, all)] : []}
          searchGroups={projects.map((p) => groupOf(p, all))}
          selectedPath={selected?.path ?? null}
          focusedSessionName={focusedSession}
          onSelectWorktree={(path) => select(path, null)}
          onSelectPane={select}
        /> : null}
      </div>
      <main className="desktop-content">
        {selected
          ? <Workspace key={selected.path} worktree={selected} focusedSession={focusedSession} onFocus={setFocusedSession} />
          : away ? <div className="desktop-empty" role="status">
              {away.displayName} on {hostLabel(away) ?? 'another Mac'} is not available.
              That Mac may be disconnected, or the worktree was removed.
            </div>
          : <div className="desktop-empty">{state.kind === 'loading' ? 'Loading…' : 'Select a worktree'}</div>}
      </main>
    </div></ProjectsContext.Provider>
  );
}
