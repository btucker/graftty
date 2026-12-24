import { promptParts } from '../chat/prompt';
import type { AgentSession, Checkpoint, ForgeEvent, WorktreeBrief, WorktreeHistory, WorktreeWireStats } from '../paneTypes';

/** Rules the agent cards share with the Mac's (`AgentCard`, `AgentMilestoneBuilder`, `SinceYouveBeenGone`). */

export type CardStatus = 'asking' | 'working' | 'idle' | 'finished';
export interface Step {
  id: string;
  kind: 'code' | 'research' | 'prompt' | 'landmark' | 'working' | 'asking' | 'idle';
  title: string;
  detail?: string;
  /** Seconds since 2001, as Swift counts. */
  at?: number;
  insertions?: number;
  deletions?: number;
  /** What happened to the pull request around this step. */
  forge?: string;
  checks?: 'failure' | 'pending';
  /** The lines are not committed yet. */
  live?: boolean;
}
export interface Churn { insertions: number; deletions: number }

const REFERENCE_DATE = 978_307_200;
export const dateOf = (timestamp: number) => new Date((timestamp + REFERENCE_DATE) * 1000);
export const swiftNow = () => Date.now() / 1000 - REFERENCE_DATE;

const churn = (insertions = 0, deletions = 0): Churn | undefined => (insertions + deletions > 0 ? { insertions, deletions } : undefined);
export const uncommittedChurn = (stats: WorktreeWireStats | null) => churn(stats?.uncommittedInsertions, stats?.uncommittedDeletions);
export const totalChurn = (stats: WorktreeWireStats | null) => churn(
  (stats?.branchInsertions ?? stats?.insertions ?? 0) + (stats?.uncommittedInsertions ?? 0),
  (stats?.branchDeletions ?? stats?.deletions ?? 0) + (stats?.uncommittedDeletions ?? 0));
export const linesOf = (step: Step) => (step.insertions ?? 0) + (step.deletions ?? 0);

/** 1,240 lines as "1.2k". */
export const compact = (count: number) => (count < 1000 ? String(count) : `${Math.round(count / 100) / 10}k`);

export function ageOf(timestamp: number, now = swiftNow()): string {
  const elapsed = now - timestamp;
  if (elapsed < 60) return 'now';
  if (elapsed < 3600) return `${Math.floor(elapsed / 60)}m`;
  return elapsed < 86_400 ? `${Math.floor(elapsed / 3600)}h` : `${Math.floor(elapsed / 86_400)}d`;
}

/** How much of a step's meter is filled, on a log scale, and how much of that is additions. */
export function meterOf(step: Step, most: number) {
  const total = linesOf(step);
  const ceiling = Math.max(total, most, 10);
  return { fill: Math.min(1, Math.max(0.14, Math.log1p(total) / Math.log1p(ceiling))), added: (step.insertions ?? 0) / total };
}

export interface TreeEntry { id: string; depth: number }
/** Agents under the one that started them, otherwise in the order given. */
export function treeOf(ids: string[], parentOf: (id: string) => string | undefined): TreeEntry[] {
  const parent = shownParent(ids, parentOf);
  const placed = new Set<string>();
  const entries: TreeEntry[] = [];
  const visit = (id: string, depth: number) => {
    if (placed.has(id)) return;
    placed.add(id);
    entries.push({ id, depth: Math.min(depth, 2) });
    for (const child of ids) if (parent(child) === id) visit(child, depth + 1);
  };
  for (const id of ids) if (parent(id) === undefined) visit(id, 0);
  // Agents that name each other as parents have no first one.
  for (const id of ids) visit(id, 0);
  return entries;
}
/** An agent's parent while that has a card too. */
export const shownParent = (ids: string[], parentOf: (id: string) => string | undefined) => (id: string) => {
  const parent = parentOf(id);
  return parent !== undefined && parent !== id && ids.includes(parent) ? parent : undefined;
};

const FORGE = { opened: 'Opened', pushed: 'Pushed', merged: 'Merged', closed: 'Closed' };
const CHECKS: Record<string, string> = { success: 'checks passed', failure: 'checks failed', pending: 'checks running' };
const checksOf = (event: ForgeEvent) => (event.checks === 'failure' || event.checks === 'pending' ? event.checks : undefined);
const forgeHeading = (event: ForgeEvent) =>
  [FORGE[event.kind] + (event.commit ? ` ${event.commit.slice(0, 7)}` : ''), `#${event.number}`, CHECKS[event.checks ?? '']].filter(Boolean).join(' · ');
const forgeLabel = (event: ForgeEvent) =>
  (event.kind === 'pushed' && event.commit ? `↑ ${event.commit.slice(0, 7)}` : `${FORGE[event.kind]} #${event.number}`);

/** The first sentence of a message, short enough for a card. */
function gist(text: string): string {
  const line = text.trim().split('\n')[0];
  const sentence = /^.*?\p{L}.*?[.!?](?=\s|$)/u.exec(line)?.[0] ?? line;
  return sentence.length > 140 ? `${sentence.slice(0, 139).trimEnd()}…` : sentence;
}

/** What the person typed in a prompt, without what Graftty or another agent added. */
function wordsOf({ source, text, parts }: NonNullable<WorktreeHistory['inputs']>[number]): string {
  if (!parts && source && !('user' in source)) return '';
  const typed = parts ? parts.filter((part) => 'user' in part.source) : promptParts(text).filter((part) => !part.from);
  return typed.map((part) => part.text).join('\n');
}

/** A pull request event this close to a step belongs to it. */
const SAME_MOMENT = 90;

/** What an unfinished agent has done, oldest first, ending with what it does now. */
export function stepsOf(agent: AgentSession, status: CardStatus, { brief, checkpoints, history, uncommitted, question }: {
  brief?: WorktreeBrief; checkpoints: Checkpoint[]; history?: WorktreeHistory; uncommitted?: Churn; question?: string;
}): Step[] {
  if (status === 'finished') return [];
  const reported = [...(agent.milestones ?? [])];
  if (agent.isPrimary) {
    for (const point of checkpoints) {
      if (!point.title.trim() || (point.agentID !== undefined && point.agentID !== agent.id)) continue;
      if (reported.some((other) => other.id === point.id || (other.title === point.title && Math.abs(other.timestamp - point.timestamp) < 2))) continue;
      reported.push(point);
    }
  }
  const steps = reported.sort((a, b) => a.timestamp - b.timestamp).map((point): Step => ({
    id: point.id, kind: churn(point.insertions, point.deletions) ? 'code' : 'research', title: point.title,
    detail: point.completed.trim() || undefined, at: point.timestamp, insertions: point.insertions, deletions: point.deletions,
  }));
  for (const event of agent.isPrimary ? history?.forgeEvents ?? [] : []) {
    const near = steps.filter((step) => Math.abs(step.at! - event.timestamp) <= SAME_MOMENT)
      .sort((a, b) => Math.abs(a.at! - event.timestamp) - Math.abs(b.at! - event.timestamp))[0];
    if (near) {
      Object.assign(near, { forge: forgeLabel(event), checks: checksOf(event), detail: [near.detail, forgeHeading(event)].filter(Boolean).join('\n') });
    } else {
      steps.push({ id: event.id, kind: 'landmark', title: forgeHeading(event), detail: event.title || undefined, at: event.timestamp,
        forge: forgeLabel(event), checks: checksOf(event) });
    }
  }
  // Until the lead has reported enough, its conversation stands in.
  if (agent.isPrimary && steps.length < 2) {
    const said = [
      ...(history?.inputs ?? []).map((input) => ({ ...input, text: wordsOf(input), kind: 'prompt' as const, by: 'You: ' })),
      ...(history?.responses ?? []).map((response) => ({ ...response, kind: 'research' as const, by: '' })),
    ].filter((entry) => entry.text.trim() && !steps.some((step) => Math.abs(step.at! - entry.timestamp) < 5)).sort((a, b) => a.timestamp - b.timestamp);
    for (const { id, kind, by, text, timestamp } of said.slice(-2)) steps.push({ id, kind, title: by + gist(text), detail: text, at: timestamp });
  }
  steps.sort((a, b) => a.at! - b.at!);
  return withPresent(steps, agent, status, brief, uncommitted, question);
}

function withPresent(steps: Step[], agent: AgentSession, status: CardStatus, brief?: WorktreeBrief, uncommitted?: Churn, question?: string): Step[] {
  const last = steps.at(-1);
  const summary = agent.nowSummary?.trim() || (agent.isPrimary ? brief?.completed.trim() : '') || undefined;
  if (status === 'idle' && !summary) return last ? [...steps.slice(0, -1), last.kind === 'landmark' || last.kind === 'prompt' ? last : { ...last, kind: 'idle' }] : [];
  const kind = status as 'asking' | 'working' | 'idle';
  const title = summary ?? (kind === 'asking' ? question ?? 'Waiting for your answer' : 'Working…');
  const editing = agent.isPrimary || steps.some((step) => linesOf(step) > 0);
  const lines = kind !== 'asking' && editing && uncommitted ? { ...uncommitted, live: true } : {};
  // The last step often already says what the agent does now.
  if (last?.title === title) return [...steps.slice(0, -1), { ...last, ...lines, kind, at: agent.nowUpdatedAt ?? last.at }];
  return [...steps, { id: 'now', kind, title, at: agent.nowUpdatedAt, detail: kind === 'asking' && question !== title ? question : undefined, ...lines }];
}

/** Who started the worktree's lead agent, and from where. */
export function lineageOf(agents: AgentSession[]): string | null {
  const source = agents.find((agent) => agent.isPrimary)?.launchSource;
  if (!source) return null;
  const via = source.viaChain?.length ? ` via ${source.viaChain.map((hop) => hop.name).join(' → ')}` : '';
  return `Started by ${source.launcherName} from ${source.launcherWorktreeName}${via}`;
}

/** What agents changed or added since the person left: changed facts first, each group newest first. */
export function changesSince(agents: AgentSession[], since: number | null) {
  if (since === null) return [];
  return agents.flatMap((agent) => (agent.revisions ?? []).filter((change) => change.timestamp > since)
    .map((change) => ({ ...change, author: agentAuthor(agent) })))
    .sort((a, b) => Number(b.kind === 'revise') - Number(a.kind === 'revise') || b.timestamp - a.timestamp);
}
const agentAuthor = (agent: AgentSession) => agent.name || agent.suggestedName || agent.provider;
