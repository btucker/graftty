import type { TeamProvider } from '../host';
import { trimForSubmit } from '../sanitizeWorktreeName';

export type AgentChoice = '' | 'shell' | TeamProvider;
export type BranchMode = 'new' | 'existing';

/** In the order the Mac offers them, which also decides the one it falls back to. */
export const AGENTS: TeamProvider[] = ['codex', 'claude', 'antigravity'];

/** A host with no default agent starts on the first one it has installed. */
export function startingAgent(defaultAgent?: string, installed?: string[]): AgentChoice {
  if (defaultAgent || !installed) return '';
  return AGENTS.find((agent) => installed.includes(agent)) ?? 'shell';
}

/** Port of the Mac's `WorktreeOptionsSummary.text`. */
export function optionsSummary({ project, name, mode, branch }: { project?: string; name: string; mode: BranchMode; branch: string }): string {
  const branchText = mode === 'existing' ? branch || 'Existing branch' : branch && branch !== name ? branch : 'New branch';
  return [project, name || 'Auto name', branchText].filter(Boolean).join(' · ');
}

/** The host names a worktree left blank, and its new branch. Port of `WorktreeNameSuggestion.canSubmit`. */
export function canCreate({ name, mode, branch }: { name: string; mode: BranchMode; branch: string }): boolean {
  return trimForSubmit(branch) !== '' || (mode === 'new' && trimForSubmit(name) === '');
}

const UNITS: [Intl.RelativeTimeFormatUnit, number][] = [['year', 31_536_000], ['month', 2_592_000], ['week', 604_800], ['day', 86_400], ['hour', 3600], ['minute', 60]];
const relative = new Intl.RelativeTimeFormat(undefined, { numeric: 'always' });

/** `date` is in seconds since 2001, as Swift sends it. */
export function agoText(date: number, now = Date.now()): string {
  const seconds = Math.max(0, now / 1000 - 978_307_200 - date);
  const [unit, size] = UNITS.find(([, length]) => seconds >= length) ?? ['second', 1] as const;
  return relative.format(-Math.floor(seconds / size), unit);
}
