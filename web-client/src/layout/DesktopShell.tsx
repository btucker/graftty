import { useMemo, useState } from 'react';
import { useLocation, useSearch, useNavigate } from '@tanstack/react-router';
import { Sidebar } from './Sidebar';
import type { WorktreePanes } from '../paneTypes';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { Workspace } from '../worktree/Workspace';
import { acknowledgeOnOpen, useLeaveWorktree } from '../worktree/useLeaveWorktree';

const SELECTED_KEY = 'graftty.selected';

function lastSelected(): string | null {
  try { return localStorage.getItem(SELECTED_KEY); } catch { return null; }
}

export function DesktopShell() {
  const { path: rawPath } = useSearch({ strict: false }) as { path?: string };
  const navigate = useNavigate();
  const { worktreeFocus, backgroundPath } = useLocation().state;
  const state = useWorktreePanes();
  const groups = state.kind === 'ready' ? state.groups : [];
  const [selectedPath, setSelectedPath] = useState<string | null>(() =>
    rawPath ? decodeURIComponent(rawPath) : worktreeFocus?.path ?? lastSelected()
  );
  const [focusedSession, setFocusedSession] = useState<string | null>(worktreeFocus?.session ?? null);

  const selected = useMemo<WorktreePanes | null>(() => {
    const all = groups.flatMap((g) => g.worktrees);
    return all.find((w) => w.path === selectedPath)
      ?? all.find((w) => w.path !== backgroundPath && w.state === 'running')
      ?? all.find((w) => w.path !== backgroundPath)
      ?? null;
  }, [groups, selectedPath, backgroundPath]);
  useLeaveWorktree(selected);

  const select = (path: string, session: string | null) => {
    const worktree = groups.flatMap((g) => g.worktrees).find((w) => w.path === path);
    if (worktree) acknowledgeOnOpen(worktree);
    setSelectedPath(path);
    setFocusedSession(session);
    try { localStorage.setItem(SELECTED_KEY, path); } catch { /* Private browsing: selection lasts for this visit. */ }
  };

  return (
    <div className="desktop-shell">
      <div className="sidebar-column">
        <button type="button" className="sidebar-add-worktree" onClick={() => void navigate({
          to: '/new',
          state: { worktreeFocus: selected ? { path: selected.path, session: focusedSession } : undefined },
        })}>+ Add worktree</button>
        {state.kind === 'error' ? <div className="form-problem" role="alert">{state.message}</div> : null}
        <Sidebar
          groups={groups}
          selectedPath={selected?.path ?? null}
          focusedSessionName={focusedSession}
          onSelectWorktree={(path) => select(path, null)}
          onSelectPane={select}
        />
      </div>
      <main className="desktop-content">
        {selected
          ? <Workspace key={selected.path} worktree={selected} focusedSession={focusedSession} onFocus={setFocusedSession} />
          : <div className="desktop-empty">{state.kind === 'loading' ? 'Loading…' : 'Select a worktree'}</div>}
      </main>
    </div>
  );
}
