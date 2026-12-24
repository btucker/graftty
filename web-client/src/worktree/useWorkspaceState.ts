import { useCallback, useState } from 'react';

/** How this browser last arranged a worktree. The Mac keeps its own arrangement. */
export interface WorkspaceState {
  session?: string;
  shell?: string;
  /** Sessions shown as Chat; agents otherwise open in their terminal, as on the Mac. */
  chat?: string[];
  drawer?: boolean;
  context?: boolean;
  files?: boolean;
}

const KEY = 'graftty.workspace.';

function read(path: string): WorkspaceState {
  try { return (JSON.parse(localStorage.getItem(KEY + path) ?? '{}') ?? {}) as WorkspaceState; } catch { return {}; }
}

export function useWorkspaceState(path: string): [WorkspaceState, (change: Partial<WorkspaceState>) => void] {
  // Keyed by path so switching worktrees reads the new one in the same render.
  const [states, setStates] = useState<Record<string, WorkspaceState>>({});
  const state = states[path] ?? read(path);
  const update = useCallback((change: Partial<WorkspaceState>) => {
    const next = { ...read(path), ...change };
    try { localStorage.setItem(KEY + path, JSON.stringify(next)); } catch { /* Private browsing: keep it for this visit. */ }
    setStates((all) => ({ ...all, [path]: { ...all[path], ...next } }));
  }, [path]);
  return [state, update];
}
