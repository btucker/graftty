import { hostFetch } from './browserApproval';
import type { AgentSession, AttentionSource, Checkpoint, PurposeChange, WorktreeHistory } from './paneTypes';

/** What a host leaves out of its rows (`WorktreeDetail`). */
export interface WorktreeDetail {
  revision: string;
  history?: WorktreeHistory;
  briefHistory?: Checkpoint[];
  briefPurposeChanges?: PurposeChange[];
  agents?: Pick<AgentSession, 'id' | 'result' | 'milestones' | 'launchSource'>[];
}

/** Commands a browser may send; the host's allowlist is `isAvailableToBrowsers` (WEB-10.1). */
export interface Occurrence { timestamp?: number; timestampExact?: number; text: string; source?: AttentionSource }
export type QueueAction =
  | { archive: { blockerID?: string } } | { restore: object } | { block: object } | { unblock: { id?: string } };
export type WorktreeCommand =
  | { type: 'open' | 'worktree_detail'; worktreeID: string }
  | { type: 'rename'; worktreeID: string; name: string }
  | { type: 'delete'; worktreeID: string; force: boolean }
  | { type: 'acknowledge_occurrence'; worktreeID: string; paneID?: string; occurrence: Occurrence }
  | { type: 'answer_request'; worktreeID: string; paneID: string; occurrence: Occurrence; text: string }
  | { type: 'explain_request'; worktreeID: string; paneID: string }
  | { type: 'set_worktree_pinned'; repositoryID: string; worktreeID: string; isPinned: boolean }
  | { type: 'set_worktree_queue'; repositoryID: string; worktreeID: string; entryID: string; queueAction: QueueAction }
  | { type: 'list_repositories' }
  | { type: 'agent_models'; provider: TeamProvider; target: string }
  | { type: 'add_agent'; worktreeID: string; provider?: string; operationID: string }
  | { type: 'worktree_icon'; worktreeID: string; revision: string; preferSVG: boolean }
  | { type: 'project_icon'; repositoryID: string; revision: string };
export type PaneCommand =
  | { type: 'split'; target: string; direction: 'horizontal' | 'vertical' }
  | { type: 'close'; target: string; confirmIfRunning?: boolean };

export type TeamProvider = 'codex' | 'claude' | 'antigravity';
export interface RepositoryBranch {
  name: string; lastCommitDate: number; mountedWorktreeID?: string; pullRequest?: { number: number; title: string };
}
/** What the Add Worktree form needs from the host's `RemoteRepositoryInfo`. */
export interface RepositoryDetails { id: string; branches: RepositoryBranch[]; defaultAgentProvider?: string; installedAgents?: string[] }

export interface WorktreeReply {
  type: string;
  repositories?: RepositoryDetails[];
  agentModels?: string[];
  worktreeID?: string;
  paneID?: string;
  svg?: string;
  hue?: number;
  imageData?: string;
  detailResult?: { kind: 'detail' | 'unchanged' | 'empty'; detail?: WorktreeDetail };
}

export class HostError extends Error {
  constructor(message: string, readonly code: string, readonly forceAllowed = false, readonly shortStatus: string | null = null) {
    super(message);
  }
}

/** Sends a request with the headers every host POST needs. A refusal becomes a `HostError`. */
export async function postToHost(path: string, body: unknown): Promise<Response> {
  const response = await hostFetch(path, {
    method: 'POST',
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json', 'X-Graftty-Request': '1' },
    body: JSON.stringify(body),
  });
  if (!response.ok) {
    const failure = (await response.json().catch(() => ({}))) as { error?: string };
    throw new HostError(failure.error ?? `Request failed (${response.status})`, String(response.status));
  }
  return response;
}

async function post<T>(path: string, body: unknown): Promise<T> {
  return (await (await postToHost(path, body)).json()) as T;
}

/** Runs a worktree command; the host's own refusal becomes a `HostError`. */
export async function worktreeCommand(command: WorktreeCommand): Promise<WorktreeReply> {
  const reply = await post<WorktreeReply & { code?: string; message?: string; forceAllowed?: boolean; shortStatus?: string }>(
    '/host/worktree-management', command);
  if (reply.type === 'error') {
    throw new HostError(reply.message ?? 'The Mac refused this command', reply.code ?? 'error',
      reply.forceAllowed === true, reply.shortStatus ?? null);
  }
  return reply;
}

export async function paneCommand(command: PaneCommand): Promise<{ createdSessionName?: string }> {
  const reply = await post<{ ok: boolean; createdSessionName?: string; code?: string; message?: string }>(
    '/host/pane-control', command);
  if (!reply.ok) throw new HostError(reply.message ?? 'The Mac refused this command', reply.code ?? 'error');
  return reply;
}

/** WebSocket subprotocols carrying a fresh single-use credential (WEB-2.8). */
export async function webSocketProtocols(signal: AbortSignal): Promise<string[]> {
  const response = await hostFetch('/ws-token', {
    credentials: 'same-origin',
    headers: { 'X-Graftty-Request': '1' },
    cache: 'no-store',
    signal,
  });
  if (!response.ok) throw new Error('WebSocket credential unavailable');
  return ['graftty', `graftty-auth.${await response.text()}`];
}

export function webSocketURL(path: string): string {
  return `${window.location.protocol === 'https:' ? 'wss' : 'ws'}://${window.location.host}${path}`;
}

/** `crypto.randomUUID` exists because the host only serves secure contexts. */
export const newID = () => crypto.randomUUID().toUpperCase();
