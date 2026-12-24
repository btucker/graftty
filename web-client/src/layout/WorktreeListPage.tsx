import { Link, useNavigate } from '@tanstack/react-router';
import { useProjects } from '../hooks/useProjects';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { paneLeaves } from '../paneTypes';
import { acknowledgeOnOpen } from '../worktree/useLeaveWorktree';
import { Icon } from '../theme/Icon';
import { ProjectsContext } from './ProjectIcon';
import { Sidebar } from './Sidebar';

export function WorktreeListPage() {
  const state = useWorktreePanes();
  const projects = useProjects();
  const navigate = useNavigate();
  if (state.kind === 'loading') return <div className="picker-status">Loading…</div>;
  if (state.kind === 'error') return <div className="picker-status picker-error">{state.message}</div>;

  const open = (path: string, session?: string) => {
    const worktree = state.groups.flatMap((group) => group.worktrees).find((wt) => wt.path === path);
    if (worktree) acknowledgeOnOpen(worktree);
    const leaves = paneLeaves(worktree?.layout ?? null);
    const target = session ?? (leaves.length === 1 ? leaves[0].sessionName : undefined);
    void navigate(target
      ? { to: '/session/$name', params: { name: target } }
      : { to: '/worktree/$path', params: { path: encodeURIComponent(path) } });
  };

  return (
    <div className="compact-list">
      <div className="picker-header">
        <h1>Worktrees</h1>
        <Link to="/new" className="picker-add-worktree"><Icon name="plus" />Add worktree</Link>
      </div>
      <ProjectsContext.Provider value={projects}><Sidebar groups={state.groups} selectedPath={null} focusedSessionName={null} onSelectWorktree={open} onSelectPane={open} /></ProjectsContext.Provider>
    </div>
  );
}
