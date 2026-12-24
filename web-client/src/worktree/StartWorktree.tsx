import { useState } from 'react';
import { worktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';

const MESSAGES = {
  creating: 'Creating this worktree…', deleting: 'Deleting this worktree…', stale: 'This worktree is missing on disk.',
} as const;

/** Stands in for the panes of a worktree that has none. */
export function StartWorktree({ worktree }: { worktree: WorktreePanes }) {
  const [starting, setStarting] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const { state } = worktree;
  if (state === 'creating' || state === 'deleting' || state === 'stale') return <div className="desktop-empty">{MESSAGES[state]}</div>;
  if (state === 'running') return <div className="desktop-empty">No terminals are open.</div>;
  const start = async () => {
    setStarting(true);
    setProblem(null);
    try {
      await worktreeCommand({ type: 'open', worktreeID: worktree.path });
    } catch (error) {
      setProblem(error instanceof Error ? error.message : String(error));
      setStarting(false);
    }
  };
  return (
    <div className="desktop-empty">
      <p>{worktree.displayName} is not running.</p>
      <button type="button" className="button" disabled={starting} onClick={() => void start()}>{starting ? 'Starting…' : 'Start'}</button>
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
    </div>
  );
}
