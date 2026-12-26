import type { Occurrence, QueueAction } from '../host';
import {
  displayTitle, paneLeaves,
  type AgentSession, type AgentStop, type AttentionOption, type PaneLeaf, type WorktreePanes, type WorktreeQueue,
} from '../paneTypes';
import { cloudStatus } from './cloud';

export interface WorktreeQuestion {
  text: string;
  background?: string;
  options: AttentionOption[];
  /** Paths the question names, as the agent wrote them. */
  files: string[];
  /** The shared files the host linked to the question. */
  previewID?: string;
  /** The pane that asked, when it is still open. */
  session: string | null;
  /** The pane that holds the marker to dismiss, or undefined when the worktree does. */
  scope: string | undefined;
  occurrence: Occurrence;
  /** False for a live provider prompt, and for an agent outside Graftty's panes: the host only types into the pane that asked. */
  canAnswer: boolean;
  askedAt: number;
}
export interface WorktreeNotice { text: string; session: string | null; scope: string | undefined; occurrence: Occurrence; askedAt: number }
export type WorktreeStatus =
  | { kind: 'question'; text: string }
  | { kind: 'notice'; text: string }
  | { kind: 'working'; text: string }
  | { kind: 'summary'; text: string; unread: boolean }
  | { kind: 'none' };

export const stopOccurrence = (stop: AgentStop): Occurrence =>
  ({ timestamp: stop.timestamp, timestampExact: stop.timestamp, text: `${stop.agentName} stopped`, source: 'agentStop' });

function hasResumed(stop: AgentStop, wt: WorktreePanes): boolean {
  const progress = wt.sidebar?.agentProgressTimes ?? {};
  const at = stop.providerSessionKey ? progress[stop.providerSessionKey] : Math.max(-Infinity, ...Object.values(progress));
  return at !== undefined && at >= stop.timestamp;
}

/** The pane a stop came from, or null once that pane has closed. */
function stopSession(stop: AgentStop, wt: WorktreePanes): string | null {
  const leaves = paneLeaves(wt.layout);
  if (stop.paneSlotID) return leaves.find((leaf) => wt.sidebar?.paneIDs?.[leaf.sessionName] === stop.paneSlotID)?.sessionName ?? null;
  if (stop.paneTitle?.trim()) {
    const matches = leaves.filter((leaf) => leaf.title === stop.paneTitle);
    return matches.length === 1 ? matches[0].sessionName : null;
  }
  return leaves.length === 1 ? leaves[0].sessionName : null;
}

/** The finished turn nobody has looked at yet, unless its agent has moved on. */
function unseenStop(wt: WorktreePanes): AgentStop | null {
  const stop = wt.sidebar?.unseenAgentStop;
  return stop && !hasResumed(stop, wt) ? stop : null;
}

function paneOccurrence(leaf: PaneLeaf, wt: WorktreePanes): Occurrence {
  const slot = wt.sidebar?.paneIDs?.[leaf.sessionName] ?? leaf.sessionName;
  const timestamp = wt.sidebar?.attentionTimestamps?.[slot] ?? leaf.attentionTimestamp;
  return {
    ...(timestamp === undefined ? {} : { timestamp, timestampExact: timestamp }),
    text: leaf.attentionText ?? '',
    ...(leaf.attentionSource ? { source: leaf.attentionSource } : {}),
  };
}

/** A marker the worktree itself holds, rather than one of its panes. */
function ownOccurrence(wt: WorktreePanes, text: string): Occurrence {
  const timestamp = wt.sidebar?.attentionTimestamps?.worktree ?? wt.attentionTimestamp;
  return {
    ...(timestamp === undefined ? {} : { timestamp, timestampExact: timestamp }),
    text,
    ...(wt.attentionSource ? { source: wt.attentionSource } : {}),
  };
}

export function questionOf(wt: WorktreePanes): WorktreeQuestion | null {
  const stop = unseenStop(wt);
  const need = stop?.recap?.need?.trim();
  if (stop && need) {
    const session = stopSession(stop, wt);
    return { text: need, background: stop.recap?.catchUp, options: stop.recap?.options ?? [], files: stop.recap?.files ?? [],
      previewID: stop.questionPreviewID, session, scope: undefined,
      occurrence: stopOccurrence(stop), canAnswer: session !== null && stop.paneSlotID !== undefined, askedAt: stop.timestamp };
  }
  const prompt = paneLeaves(wt.layout).find((leaf) => leaf.attentionText && leaf.attentionSource === 'agentStop' && !leaf.isBusy);
  // A prompt whose pane the host could not tell is kept on the worktree.
  const own = wt.attentionSource === 'agentStop' ? wt.attentionText : null;
  if (!prompt && !own) return null;
  const occurrence = prompt ? paneOccurrence(prompt, wt) : ownOccurrence(wt, own!);
  return { text: occurrence.text, options: [], files: [], session: prompt?.sessionName ?? null, scope: prompt?.sessionName, occurrence,
    canAnswer: false, askedAt: occurrence.timestampExact ?? -Infinity };
}

/** What the worktree tells the person. A finished shell command is only a passing mark, as on the Mac (LAYOUT-2.58). */
export const noticesOf = (wt: WorktreePanes) => markersOf(wt).filter((marker) => marker.occurrence.source !== 'commandFinished');

/** Every plain marker the worktree and its panes hold. */
export function markersOf(wt: WorktreePanes): WorktreeNotice[] {
  const stops = wt.sidebar?.unreadAgentNotices ?? [];
  const reported = stops.map((stop): WorktreeNotice => ({
    text: stop.recap?.notice ?? `${stop.agentName} stopped`, session: stopSession(stop, wt), scope: undefined,
    occurrence: stopOccurrence(stop), askedAt: stop.timestamp,
  }));
  const text = wt.attentionSource === 'agentStop' ? null : wt.attentionText;
  const occurrence = text ? ownOccurrence(wt, text) : null;
  const own: WorktreeNotice[] = occurrence
    ? [{ text: occurrence.text, session: null, scope: undefined, occurrence, askedAt: occurrence.timestampExact ?? -Infinity }]
    : [];
  const panes = paneLeaves(wt.layout)
    .filter((leaf) => leaf.attentionText && leaf.attentionSource !== 'agentStop' && !leaf.isBusy)
    .map((leaf): WorktreeNotice => {
      const occurrence = paneOccurrence(leaf, wt);
      return { text: leaf.attentionText!, session: leaf.sessionName, scope: leaf.sessionName, occurrence,
        askedAt: occurrence.timestampExact ?? -Infinity };
    });
  return [...reported, ...own, ...panes];
}

/** A finished turn that asked nothing: leaving the worktree marks it seen (STATE-2.13). */
export function routineStop(wt: WorktreePanes): AgentStop | null {
  const stop = wt.sidebar?.unseenAgentStop;
  return stop && !stop.recap?.need?.trim() && !stop.recap?.notice ? stop : null;
}

function busyPanes(wt: WorktreePanes): PaneLeaf[] {
  const stop = unseenStop(wt);
  // Pane activity lags a stop, so the pane that stopped does not count as working.
  const stopped = stop ? stopSession(stop, wt) : null;
  return paneLeaves(wt.layout).filter((leaf) => leaf.isBusy && (!stop || (stopped !== null && leaf.sessionName !== stopped)));
}

/** Agents working in a worktree. One set aside in Blocked or Archive counts none. */
export function busyAgents(wt: WorktreePanes): number {
  if (wt.sidebar?.queue) return 0;
  return wt.cloud ? Number(cloudStatus(wt.cloud).kind === 'working') : busyPanes(wt).length;
}

/** Whether a worktree has something the person has not dealt with: a question, a notice or an unread finished turn. */
export function waitsForPerson(wt: WorktreePanes): boolean {
  if (wt.sidebar?.queue || isArchived(wt)) return false;
  const { kind } = statusOf(wt);
  // While another agent works, the status line says so instead of naming the finished turn.
  return kind === 'question' || kind === 'notice' || unseenStop(wt) !== null;
}

/** The one line a row shows under its name, in the Mac sidebar's order of importance. */
export function statusOf(wt: WorktreePanes): WorktreeStatus {
  if (wt.cloud) {
    const { kind, text } = cloudStatus(wt.cloud);
    return kind === 'waiting' ? { kind: 'notice', text } : kind === 'working' ? { kind, text } : { kind: 'summary', text, unread: false };
  }
  const question = questionOf(wt);
  if (question) return { kind: 'question', text: question.text };
  const notice = noticesOf(wt)[0];
  if (notice) return { kind: 'notice', text: notice.text };
  const stop = unseenStop(wt);
  const working = busyPanes(wt);
  if (working.length === 1) return { kind: 'working', text: displayTitle(working[0]) };
  if (working.length > 1) return { kind: 'working', text: `${working.length} agents working` };
  const text = wt.sidebar?.brief?.completed.trim() || (stop ? `${stop.agentName} stopped` : '');
  return text ? { kind: 'summary', text, unread: stop !== null } : { kind: 'none' };
}

export const blockerOf = (queue: WorktreeQueue | undefined) => (queue && 'blocked' in queue ? queue.blocked._0 : null);
export const isArchived = (wt: WorktreePanes) =>
  (wt.sidebar?.queue !== undefined && 'archived' in wt.sidebar.queue)
  || (wt.state === 'stale' && !wt.isMainCheckout && !wt.sidebar?.isPinned);

export interface WorktreeSections {
  pinned: WorktreePanes[];
  working: WorktreePanes[];
  recent: WorktreePanes[];
  blocked: WorktreePanes[];
  archived: WorktreePanes[];
}

const isWaitingInCloud = (wt: WorktreePanes) => wt.cloud !== undefined && cloudStatus(wt.cloud).kind === 'waiting';
const askedAt = (wt: WorktreePanes) => (isWaitingInCloud(wt) ? wt.sidebar?.activityTime : undefined) ?? questionOf(wt)?.askedAt ?? noticesOf(wt)[0]?.askedAt ?? -Infinity;
const byActivity = (a: WorktreePanes, b: WorktreePanes) => (b.sidebar?.activityTime ?? 0) - (a.sidebar?.activityTime ?? 0);

/** Worktrees waiting for the person, newest request first. */
export function needsYou(worktrees: WorktreePanes[]): WorktreePanes[] {
  return worktrees
    .filter((wt) => !wt.sidebar?.queue && !isArchived(wt) && (isWaitingInCloud(wt) || questionOf(wt) || noticesOf(wt).length > 0))
    .sort((a, b) => askedAt(b) - askedAt(a));
}

export function sectionsOf(worktrees: WorktreePanes[]): WorktreeSections {
  const sections: WorktreeSections = { pinned: [], working: [], recent: [], blocked: [], archived: [] };
  for (const wt of worktrees) {
    if (isArchived(wt)) sections.archived.push(wt);
    else if (wt.isMainCheckout || wt.sidebar?.isPinned) sections.pinned.push(wt);
    else if (blockerOf(wt.sidebar?.queue)) sections.blocked.push(wt);
    else if (wt.state === 'creating' || statusOf(wt).kind === 'working') sections.working.push(wt);
    else sections.recent.push(wt);
  }
  sections.pinned.sort((a, b) => Number(b.isMainCheckout) - Number(a.isMainCheckout)
    || compareRank(a.sidebar?.pinnedRank, b.sidebar?.pinnedRank));
  sections.working.sort(byActivity);
  sections.recent.sort(byActivity);
  return sections;
}

// Ranks are ASCII sort keys, so compare code units rather than locale order.
function compareRank(a = '~', b = '~'): number { return a < b ? -1 : a > b ? 1 : 0; }

/** The host's row identity, needed to change a worktree's queue. */
export function entryIDOf(wt: WorktreePanes): string | null {
  const prefix = `${wt.sidebar?.projectID}:`;
  return wt.sidebar?.id.startsWith(prefix) ? wt.sidebar.id.slice(prefix.length) : null;
}

export function queueActions(wt: WorktreePanes): { title: string; action: QueueAction }[] {
  const queue = wt.sidebar?.queue;
  const blocker = blockerOf(queue);
  if (blocker) {
    return [{ title: 'Mark unblocked', action: { unblock: { id: blocker.id } } },
      { title: 'Archive', action: { archive: { blockerID: blocker.id } } }];
  }
  if (queue) return [{ title: 'Restore', action: { restore: {} } }];
  return [{ title: 'Mark blocked', action: { block: {} } }, { title: 'Archive', action: { archive: {} } }];
}

export const isCompleted = (agent: AgentSession) => agent.completionID !== undefined || agent.status === 'closed';
export const PROVIDERS: Record<string, string> = { claude: 'Claude', codex: 'Codex', antigravity: 'Antigravity' };

const SHELLS = ['zsh', 'bash', 'fish', 'sh'];
/** A name or title that says nothing about what the agent does, as the Mac judges it. */
function isGeneric(text: string, provider: string): boolean {
  const lower = text.trim().toLowerCase();
  return lower === '' || lower === 'terminal' || lower === 'shell' || lower === provider || lower.startsWith(`${provider}-`)
    || /^agent( \d+)?$/.test(lower) || /^(this )?graftty agent/.test(lower)
    || SHELLS.includes(lower.replace(/^-/, '')) || SHELLS.some((shell) => [' — ', ' – ', ' - '].some((dash) => lower.endsWith(dash + shell)));
}

/** What to call an agent: its own name, else one the host made, else what its terminal says it is doing. */
export function agentName(agent: AgentSession, terminalTitle = ''): string {
  if (!isGeneric(agent.name, agent.provider)) return agent.name;
  if (agent.suggestedName) return agent.suggestedName;
  // Providers put a status mark before the title.
  const title = terminalTitle.replace(/^[^\p{L}\p{N}]+/u, '').trim();
  if (!isGeneric(title, agent.provider)) return title;
  return agent.isPrimary ? 'Lead' : agent.name || PROVIDERS[agent.provider] || agent.provider;
}

/** The worktree's panes as the Mac arranges them: agents on the stage, shells in the drawer. */
export function workspaceOf(wt: WorktreePanes) {
  const leaves = paneLeaves(wt.layout);
  const live = new Set(leaves.map((leaf) => leaf.sessionName));
  const agents = wt.agents ?? [];
  const staged = agents.filter((agent) => agent.sessionName && live.has(agent.sessionName) && !isCompleted(agent));
  const owned = new Set(staged.map((agent) => agent.sessionName));
  return {
    staged,
    finished: agents.filter(isCompleted),
    shells: leaves.filter((leaf) => !owned.has(leaf.sessionName)),
  };
}
