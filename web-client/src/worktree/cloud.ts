import type { CloudAgent } from '../paneTypes';

export interface CloudStatus { kind: 'waiting' | 'working' | 'idle'; text: string }

/** Swift reference dates count from 2001-01-01. */
const dateOf = (timestamp: number) => new Date((timestamp + 978_307_200) * 1000);

/** A cloud agent has no panes to read, so its phase is its status (`CloudAgentStatus.swift`). */
export function cloudStatus(agent: CloudAgent, now = Date.now()): CloudStatus {
  if (agent.isUnavailable) return { kind: 'idle', text: 'Not connected' };
  if (agent.problem) return { kind: 'waiting', text: agent.problem };
  switch (agent.phase) {
    case 'needsApproval': return { kind: 'waiting', text: 'Waiting for your approval' };
    case 'budgetReached': return { kind: 'waiting', text: 'Reached its spending limit' };
    case 'working': return { kind: 'working', text: 'Working' };
  }
  if (agent.isPaused) return { kind: 'idle', text: 'Schedule paused' };
  if (agent.nextRun !== undefined && dateOf(agent.nextRun).getTime() > now) {
    return { kind: 'idle', text: `Next run ${day(dateOf(agent.nextRun), now)}` };
  }
  return { kind: 'idle', text: agent.phase === 'ended' ? 'Ended' : 'Finished' };
}

/** A weekday is only clear within the coming week. */
function day(date: Date, now: number): string {
  const soon = date.getTime() - now < 6 * 86_400_000;
  return date.toLocaleString(undefined, {
    ...(soon ? { weekday: 'short' } : { month: 'short', day: 'numeric' }), hour: 'numeric', minute: '2-digit',
  });
}
