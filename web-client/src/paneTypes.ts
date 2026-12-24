export type AttentionSource = 'agentStop' | 'userNotify' | 'commandFinished';
export type WorktreeWireState = 'closed' | 'running' | 'stale' | 'creating' | 'deleting';

export interface PaneLeaf {
  kind: 'leaf';
  sessionName: string;
  title: string;
  attentionText: string | null;
  isBusy: boolean;
  attentionSource: AttentionSource | null;
  attentionTimestamp?: number;
}
export interface PaneSplit {
  kind: 'split';
  direction: 'horizontal' | 'vertical';
  ratio: number;
  left: PaneLayoutNode;
  right: PaneLayoutNode;
}
export type PaneLayoutNode = PaneLeaf | PaneSplit;

export interface PRBadge {
  number: number;
  state: 'open' | 'merged' | 'closed';
  checks: 'pending' | 'success' | 'failure' | 'none';
  mergeable: 'mergeable' | 'conflicting' | 'unknown';
  url: string;
}
export interface WorktreeWireStats {
  ahead: number;
  behind: number;
  hasUncommittedChanges: boolean;
  baseRef: string | null;
  insertions?: number;
  deletions?: number;
  /** Lines not committed yet. */
  uncommittedInsertions?: number;
  uncommittedDeletions?: number;
  /** The whole branch, which stays after a push. */
  branchInsertions?: number;
  branchDeletions?: number;
}

/** A choice an agent offered with its question. */
export interface AttentionOption { label: string; cost?: string; suggested?: boolean }
export interface AttentionRecap {
  title: string;
  context?: string;
  completed: string;
  next: string;
  need?: string;
  catchUp?: string;
  options?: AttentionOption[];
  files?: string[];
  notice?: string;
}
/** A finished agent turn. Timestamps are seconds since 2001-01-01, as Swift encodes them. */
export interface AgentStop {
  agentName: string;
  timestamp: number;
  recap?: AttentionRecap;
  paneTitle?: string;
  paneSlotID?: string;
  providerSessionKey?: string;
  /** The shared files to read beside the question. */
  questionPreviewID?: string;
}
export interface Checkpoint {
  id: string; timestamp: number; title: string; completed: string; decisions: string[];
  agentID?: string;
  /** Lines changed since the checkpoint before. */
  insertions?: number;
  deletions?: number;
}
export interface PurposeChange { title: string; timestamp: number }
/** Something that happened to the worktree's pull request. */
export interface ForgeEvent {
  id: string; kind: 'opened' | 'pushed' | 'merged' | 'closed'; timestamp: number; number: number; title: string;
  commit?: string; checks?: string;
}
/** Who wrote a prompt, as Swift encodes the enum. */
export type PromptSource = { user: object } | { agent: { _0?: string } } | { generated: object };
export interface WorktreeHistory {
  inputs?: { id: string; timestamp: number; text: string; source?: PromptSource; parts?: { source: PromptSource; text: string }[] }[];
  responses?: { id: string; timestamp: number; text: string }[];
  forgeEvents?: ForgeEvent[];
}
export interface WorktreeBrief {
  title: string;
  context?: string;
  completed: string;
  next: string;
  decisions: string[];
  updatedAt: number;
  history: Checkpoint[];
  purposeChanges?: PurposeChange[];
}
export type WorktreeQueue = { archived: object } | { blocked: { _0: { id: string; reason?: string } } };
export interface SidebarMetadata {
  id: string;
  projectID: string;
  /** Session name to the host's stable pane slot. */
  paneIDs?: Record<string, string>;
  attentionTimestamps?: Record<string, number>;
  unseenAgentStop?: AgentStop;
  unreadAgentNotices?: AgentStop[];
  lastAgentStop?: AgentStop;
  brief?: WorktreeBrief;
  history?: WorktreeHistory;
  agentProgressTimes?: Record<string, number>;
  emoji?: string;
  drawingRevision?: string;
  emojiChosenByUser?: boolean;
  queue?: WorktreeQueue;
  isPinned?: boolean;
  activityTime?: number;
  pinnedRank?: string;
  /** Set when the host left history and results out of the row (`worktree_detail`). */
  detailRevision?: string;
}
export interface AgentSession {
  id: string;
  name: string;
  provider: string;
  status: string;
  sessionName?: string;
  completionID?: string;
  result?: string;
  chatAvailable?: boolean;
  /** The provider conversation Chat would open; it changes when the agent starts a new one. */
  chatConversationID?: string;
  role?: string;
  suggestedName?: string;
  nowSummary?: string;
  isPrimary?: boolean;
  /** The host started this agent, rather than finding one started by hand in a shell. */
  launched?: boolean;
  requestedModel?: string;
  /** The agent in this worktree that started this one. */
  parentAgentID?: string;
  startedBy?: string;
  finishedAt?: number;
  nowUpdatedAt?: number;
  milestones?: Checkpoint[];
  launchSource?: { launcherName: string; launcherWorktreeName: string; viaChain?: { name: string }[] };
  /** Facts the agent changed or added. */
  revisions?: { id: string; timestamp: number; kind: 'revise' | 'extend'; subject: string; now: string; was?: string }[];
}
/** The host a row belongs to. `relayDepth` is 0 on this Mac, and on a cloud agent's own row. */
export interface WorktreeOrigin { deviceID: { value: string }; deviceLabel: string; relayDepth: number }
/** Present on a row that runs at a cloud provider instead of on a host. */
export interface CloudAgent {
  provider: string;
  phase: 'working' | 'needsApproval' | 'budgetReached' | 'finished' | 'ended';
  nextRun?: number;
  isPaused: boolean;
  problem?: string;
  /** Its connection failed the last read, so nothing is known to be running. */
  isUnavailable?: boolean;
}
export interface WorktreePort { host: string; port: number; processName: string; scope: 'loopback' | 'lan' }

export interface WorktreePanes {
  path: string;
  displayName: string;
  repoDisplayName: string;
  displayBranch: string;
  state: WorktreeWireState;
  isMainCheckout: boolean;
  prBadge: PRBadge | null;
  stats: WorktreeWireStats | null;
  attentionText: string | null;
  layout: PaneLayoutNode | null;
  // The bundle ships inside its host, so these nested values are typed, not
  // re-validated. worktree-panes-web.json ties the types to the Swift encoder.
  repositoryID?: string;
  attentionSource?: AttentionSource;
  attentionTimestamp?: number;
  sidebar?: SidebarMetadata;
  agents?: AgentSession[];
  ports?: WorktreePort[];
  installedAgents?: string[];
  origin?: WorktreeOrigin;
  cloud?: CloudAgent;
}

const ATTENTION_SOURCES: AttentionSource[] = ['agentStop', 'userNotify', 'commandFinished'];
const WORKTREE_STATES: WorktreeWireState[] = ['closed', 'running', 'stale', 'creating', 'deleting'];

function str(v: unknown, fallback = ''): string { return typeof v === 'string' ? v : fallback; }
function strOrNull(v: unknown): string | null { return typeof v === 'string' ? v : null; }

function parseLayout(value: unknown): PaneLayoutNode | null {
  if (!value || typeof value !== 'object') return null;
  const o = value as Record<string, unknown>;
  if (o.kind === 'leaf') {
    if (typeof o.sessionName !== 'string') return null;
    const source = ATTENTION_SOURCES.includes(o.attentionSource as AttentionSource)
      ? (o.attentionSource as AttentionSource) : null;
    return {
      kind: 'leaf',
      sessionName: o.sessionName,
      title: str(o.title),
      attentionText: strOrNull(o.attentionText),
      isBusy: o.isBusy === true,
      attentionSource: source,
      ...(typeof o.attentionTimestamp === 'number' ? { attentionTimestamp: o.attentionTimestamp } : {}),
    };
  }
  if (o.kind === 'split') {
    const left = parseLayout(o.left);
    const right = parseLayout(o.right);
    if (!left || !right) return null;
    if (o.direction !== 'horizontal' && o.direction !== 'vertical') return null;
    if (typeof o.ratio !== 'number' || !Number.isFinite(o.ratio)) return null;
    return { kind: 'split', direction: o.direction, ratio: o.ratio, left, right };
  }
  return null;
}

function parsePRBadge(value: unknown): PRBadge | null {
  if (!value || typeof value !== 'object') return null;
  const o = value as Record<string, unknown>;
  if (typeof o.number !== 'number' || typeof o.url !== 'string') return null;
  return {
    number: o.number,
    state: (['open', 'merged', 'closed'].includes(o.state as string) ? o.state : 'open') as PRBadge['state'],
    checks: (['pending', 'success', 'failure', 'none'].includes(o.checks as string) ? o.checks : 'none') as PRBadge['checks'],
    mergeable: (['mergeable', 'conflicting', 'unknown'].includes(o.mergeable as string) ? o.mergeable : 'unknown') as PRBadge['mergeable'],
    url: o.url,
  };
}

function parseStats(value: unknown): WorktreeWireStats | null {
  if (!value || typeof value !== 'object') return null;
  const o = value as Record<string, unknown>;
  if (typeof o.ahead !== 'number' || typeof o.behind !== 'number') return null;
  const lines = ['insertions', 'deletions', 'uncommittedInsertions', 'uncommittedDeletions', 'branchInsertions', 'branchDeletions']
    .flatMap((key) => (typeof o[key] === 'number' ? [[key, o[key]]] : []));
  return { ahead: o.ahead, behind: o.behind, hasUncommittedChanges: o.hasUncommittedChanges === true, baseRef: strOrNull(o.baseRef), ...Object.fromEntries(lines) };
}

function parseOne(value: unknown): WorktreePanes | null {
  if (!value || typeof value !== 'object') return null;
  const o = value as Record<string, unknown>;
  if (typeof o.path !== 'string' || typeof o.displayName !== 'string' || typeof o.repoDisplayName !== 'string') return null;
  const optional = <T>(key: string, valid: boolean) => (valid ? { [key]: o[key] as T } : {});
  return {
    ...optional('repositoryID', typeof o.repositoryID === 'string'),
    ...optional('attentionSource', ATTENTION_SOURCES.includes(o.attentionSource as AttentionSource)),
    ...optional('attentionTimestamp', typeof o.attentionTimestamp === 'number'),
    ...optional('sidebar', !!o.sidebar && typeof o.sidebar === 'object'),
    ...optional('agents', Array.isArray(o.agents)),
    ...optional('ports', Array.isArray(o.ports)),
    ...optional('installedAgents', Array.isArray(o.installedAgents)),
    ...optional('origin', !!o.origin && typeof o.origin === 'object'),
    ...optional('cloud', !!o.cloud && typeof o.cloud === 'object'),
    path: o.path,
    displayName: o.displayName,
    repoDisplayName: o.repoDisplayName,
    displayBranch: str(o.displayBranch),
    state: (WORKTREE_STATES.includes(o.state as WorktreeWireState) ? o.state : 'running') as WorktreeWireState,
    isMainCheckout: o.isMainCheckout === true,
    prBadge: parsePRBadge(o.prBadge),
    stats: parseStats(o.stats),
    attentionText: strOrNull(o.attentionText),
    layout: parseLayout(o.layout),
  };
}

export function parseWorktreePanes(value: unknown): WorktreePanes[] {
  if (!Array.isArray(value)) return [];
  const out: WorktreePanes[] = [];
  for (const entry of value) {
    const parsed = parseOne(entry);
    if (parsed) out.push(parsed);
  }
  return out;
}

export function paneLeaves(node: PaneLayoutNode | null): PaneLeaf[] {
  if (!node) return [];
  if (node.kind === 'leaf') return [node];
  return [...paneLeaves(node.left), ...paneLeaves(node.right)];
}

export function displayTitle(leaf: PaneLeaf): string {
  return leaf.title === '' ? 'shell' : leaf.title;
}
