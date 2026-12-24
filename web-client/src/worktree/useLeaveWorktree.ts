import { useEffect } from 'react';
import { worktreeCommand, type Occurrence } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { markersOf, routineStop, stopOccurrence } from './status';

/** The worktree on screen, or the last one that was, as the person last saw it. */
let seen: WorktreePanes | null = null;

/** Leaving a worktree for another one marks a finished turn that asked nothing as seen (STATE-2.13). */
export function useLeaveWorktree(worktree: WorktreePanes | null) {
  useEffect(() => {
    if (!worktree) return;
    const stop = seen && seen.path !== worktree.path ? routineStop(seen) : null;
    if (seen && stop) acknowledge(seen.path, stopOccurrence(stop));
    seen = worktree;
  }, [worktree]);
}

/** Opening a worktree clears its plain notices. Agent questions and reports stay until answered or dismissed. */
export function acknowledgeOnOpen(worktree: WorktreePanes) {
  for (const marker of markersOf(worktree)) {
    if (marker.occurrence.source !== 'agentStop') acknowledge(worktree.path, marker.occurrence, marker.scope);
  }
}

function acknowledge(worktreeID: string, occurrence: Occurrence, paneID?: string) {
  // Losing this only leaves the row unread; the next visit retries.
  worktreeCommand({ type: 'acknowledge_occurrence', worktreeID, occurrence, ...(paneID ? { paneID } : {}) }).catch(() => {});
}
