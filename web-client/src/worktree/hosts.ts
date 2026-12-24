import type { WorktreePanes } from '../paneTypes';

export const isRemote = (wt: WorktreePanes) => (wt.origin?.relayDepth ?? 0) > 0;

/** The connected Mac or cloud connection a row belongs to; null for a worktree on this Mac. */
export const hostLabel = (wt: WorktreePanes): string | null =>
  (isRemote(wt) || wt.cloud ? wt.origin?.deviceLabel ?? null : null);
