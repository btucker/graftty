import { useEffect, useRef } from 'react';
import { worktreeCommand, type Occurrence } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { noticesOf, routineStop, stopOccurrence } from './status';

/** Leaving a worktree marks a finished turn that asked nothing as seen (STATE-2.13). */
export function useLeaveWorktree(worktree: WorktreePanes | null) {
  const latest = useRef(worktree);
  const path = worktree?.path;
  useEffect(() => () => {
    // Cleanups run before the effect below stores the next worktree.
    const stop = latest.current && routineStop(latest.current);
    if (path && stop) acknowledge(path, stopOccurrence(stop));
  }, [path]);
  useEffect(() => { latest.current = worktree; });
}

/** Opening a worktree clears its plain notices. Agent questions and reports stay until answered or dismissed. */
export function acknowledgeOnOpen(worktree: WorktreePanes) {
  for (const notice of noticesOf(worktree)) {
    if (notice.occurrence.source !== 'agentStop') acknowledge(worktree.path, notice.occurrence, notice.scope);
  }
}

function acknowledge(worktreeID: string, occurrence: Occurrence, paneID?: string) {
  // Losing this only leaves the row unread; the next visit retries.
  worktreeCommand({ type: 'acknowledge_occurrence', worktreeID, occurrence, ...(paneID ? { paneID } : {}) }).catch(() => {});
}
