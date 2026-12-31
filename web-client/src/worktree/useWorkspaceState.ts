import { preferences } from '../preferences';
import { useCallback, useMemo, useRef, useState } from 'react';
import { parseLayout, type WorkspaceLayout } from './workspaceLayout';

/** How this browser last arranged a worktree. The Mac keeps its own arrangement. */
export interface WorkspaceState {
  layout?: WorkspaceLayout;
  /** Sessions shown as Chat; agents otherwise open in their terminal, as on the Mac. */
  chat?: string[];
  files?: boolean;
}

const KEY = 'graftty.workspace.';

function read(path: string): WorkspaceState {
  try {
    const saved = (JSON.parse(preferences().getItem(KEY + path) ?? '{}') ?? {}) as WorkspaceState;
    return { ...saved, layout: parseLayout(saved.layout) };
  } catch { return {}; }
}

export function useWorkspaceState(path: string): [WorkspaceState, (change: Partial<WorkspaceState>) => void] {
  // Keyed by path so switching worktrees reads the new one in the same render.
  const [states, setStates] = useState<Record<string, WorkspaceState>>({});
  // Read once, so another window's arrangement does not replace the one on screen.
  const stored = useMemo(() => read(path), [path]);
  // Two updates in one event build on each other.
  const latest = useRef(states);
  const state = states[path] ?? stored;
  const update = useCallback((change: Partial<WorkspaceState>) => {
    const next = { ...(latest.current[path] ?? stored), ...change };
    latest.current = { ...latest.current, [path]: next };
    try { preferences().setItem(KEY + path, JSON.stringify(next)); } catch { /* Private browsing: keep it for this visit. */ }
    setStates(latest.current);
  }, [path, stored]);
  return [state, update];
}
