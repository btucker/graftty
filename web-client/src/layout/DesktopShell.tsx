// web-client/src/layout/DesktopShell.tsx
import { useEffect, useMemo, useState } from 'react';
import { useLocation, useSearch, useNavigate } from '@tanstack/react-router';
import { Sidebar } from './Sidebar';
import { SplitLayout } from '../panes/SplitLayout';
import { TerminalPane } from '../components/TerminalPane';
import { paneLeaves, type PaneLeaf, type WorktreePanes } from '../paneTypes';
import { useWorktreePanes } from '../hooks/useWorktreePanes';

function InteractivePaneTile({ leaf, focused }: { leaf: PaneLeaf; focused: boolean }) {
  return (
    <div className="pane-tile" data-focused={focused}
         style={{ width: '100%', height: '100%' }}>
      <TerminalPane sessionName={leaf.sessionName} role="interactive" fit="container" autoFocus={focused} />
    </div>
  );
}

export function DesktopShell() {
  const { path: rawPath } = useSearch({ strict: false }) as { path?: string };
  const navigate = useNavigate();
  const { worktreeFocus, backgroundPath } = useLocation().state;
  const state = useWorktreePanes();
  const groups = state.kind === 'ready' ? state.groups : [];
  const [selectedPath, setSelectedPath] = useState<string | null>(() =>
    rawPath ? decodeURIComponent(rawPath) : worktreeFocus?.path ?? null
  );
  const [focusedSessionName, setFocusedSessionName] = useState<string | null>(worktreeFocus?.session ?? null);

  const selected = useMemo<WorktreePanes | null>(() => {
    const all = groups.flatMap((g) => g.worktrees);
    return all.find((w) => w.path === selectedPath)
      ?? all.find((w) => w.path !== backgroundPath)
      ?? null;
  }, [groups, selectedPath, backgroundPath]);

  useEffect(() => {
    if (!selected) return;
    const leaves = paneLeaves(selected.layout);
    if (!leaves.some((l) => l.sessionName === focusedSessionName)) {
      setFocusedSessionName(leaves[0]?.sessionName ?? null);
    }
  }, [selected, focusedSessionName]);

  function handleMainMouseDown(e: React.MouseEvent) {
    const slot = (e.target as Element).closest?.('[data-session]');
    if (slot) {
      const session = slot.getAttribute('data-session');
      if (session) setFocusedSessionName(session);
    }
  }

  return (
    <div className="desktop-shell">
      <div className="sidebar-column">
        <button type="button" className="sidebar-add-worktree" onClick={() => void navigate({
          to: '/new',
          state: { worktreeFocus: selected ? { path: selected.path, session: focusedSessionName } : undefined },
        })}>+ Add worktree</button>
        <Sidebar
          groups={groups}
          selectedPath={selected?.path ?? null}
          focusedSessionName={focusedSessionName}
          onSelectWorktree={setSelectedPath}
          onSelectPane={(path, session) => { setSelectedPath(path); setFocusedSessionName(session); }}
        />
      </div>
      <main className="desktop-content" onMouseDown={handleMainMouseDown}>
        {selected?.layout
          ? <SplitLayout
              node={selected.layout}
              renderLeaf={(leaf) => (
                <InteractivePaneTile
                  leaf={leaf}
                  focused={focusedSessionName === leaf.sessionName}
                />
              )}
            />
          : <div className="desktop-empty">select a worktree</div>}
      </main>
    </div>
  );
}
