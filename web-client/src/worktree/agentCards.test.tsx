import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { agent, leaf, row } from '../testRows';
import type { AgentSession, Checkpoint, PaneLayoutNode, WorktreePanes } from '../paneTypes';
import { compact, meterOf, stepsOf, swiftNow, treeOf } from './agentCards';
import { agentName } from './status';
import { Workspace } from './Workspace';

vi.mock('../components/TerminalPane', () => ({ TerminalPane: () => null }));
beforeEach(() => vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ type: 'ok' })))));
afterEach(() => { cleanup(); vi.unstubAllGlobals(); localStorage.clear(); });

const panes = (...leaves: ReturnType<typeof leaf>[]) => leaves.slice(1).reduce<PaneLayoutNode>(
  (left, right) => ({ kind: 'split', direction: 'horizontal', ratio: 0.5, left, right }), leaves[0]);
const point = (id: string, timestamp: number, extra: Partial<Checkpoint> = {}): Checkpoint => ({ id, timestamp, title: id, completed: '', decisions: [], ...extra });
const open = (worktree: WorktreePanes) => {
  render(<Workspace worktree={worktree} focusedSession={null} onFocus={() => {}} />);
  return within(screen.getByRole('complementary', { name: 'Agents' }));
};
const brief = { title: 'Faster sync', context: 'Syncs take minutes.', completed: 'Cut to 3 s.', next: 'Measure it.', decisions: ['Keep the old index'], updatedAt: 1, history: [] as Checkpoint[] };

// @spec WEB-16.7: While the web client shows the agents column, it shall put the worktree's purpose, next step, diff and pull request above the agents' cards, leave out the current status while the lead agent's card carries it, and fold why it matters, the decisions and earlier purposes behind one row that names what it holds.
describe('purpose', () => {
  const stats = { ahead: 1, behind: 0, hasUncommittedChanges: true, baseRef: null, branchInsertions: 1200, branchDeletions: 30, uncommittedInsertions: 40 };
  const purposeChanges = ['One', 'Two', 'Three', 'Four'].map((title, index) => ({ title, timestamp: index * 90_000 }));

  it('leads with the purpose, its next step and the diff', () => {
    const column = open(row('a', { stats, agents: [agent('lead', { sessionName: 's-a', isPrimary: true })], sidebar: { brief: { ...brief, purposeChanges } } }));
    const purpose = within(column.getByRole('region', { name: 'Purpose' }));
    expect(purpose.getByRole('heading', { level: 2 }).textContent).toBe('Faster sync');
    expect(purpose.getByText('Measure it.', { exact: false }).textContent).toBe('Next → Measure it.');
    expect(purpose.getByRole('img', { name: '1240 insertions, 30 deletions' }).textContent).toBe('+1.2k -30');
    // The lead's own card says it.
    expect(purpose.queryByText('Cut to 3 s.')).toBeNull();
    expect(column.getByText('Cut to 3 s.')).toBeTruthy();
    const about = purpose.getByText('Why · 1 decision · 4 purposes').closest('details')!;
    expect(about.open).toBe(false);
    expect(within(about).queryByText('One')).toBeNull();
    fireEvent.click(within(about).getByRole('button', { name: '1 earlier' }));
    expect(within(about).getByText('One')).toBeTruthy();
  });

  it('says where the work stands when no lead agent does', () => {
    const column = open(row('a', { sidebar: { brief: { ...brief, history: [point('Found the cause', 5)] } } }));
    expect(column.getByText('Cut to 3 s.')).toBeTruthy();
    expect(column.getByText('Why · 1 decision · History')).toBeTruthy();
    expect(column.getByText('Found the cause')).toBeTruthy();
  });

  // @spec WEB-16.8: When a person returns to a worktree in which agents changed or added facts since the person last left it in that browser, the web client shall list those changes under its purpose, changed facts first, showing two and folding the rest behind a count.
  it('lists what changed since the last visit', () => {
    const change = (id: string, minutesAgo: number, was?: string) =>
      ({ id, timestamp: swiftNow() - minutesAgo * 60, kind: was ? 'revise' as const : 'extend' as const, subject: id, now: `now ${id}`, ...(was ? { was } : {}) });
    const worktree = row('a', { agents: [agent('lead', { sessionName: 's-a', revisions: [change('Seen', 90), change('Port', 10, '8080'), change('Extra', 5), change('Other', 2)] })], sidebar: { brief } });
    expect(open(worktree).queryByText(/Since you’ve been gone/)).toBeNull();
    cleanup();
    localStorage.setItem('graftty.left./r/a', String(swiftNow() - 42 * 60));
    const column = open(worktree);
    expect(column.getByText('Since you’ve been gone · 42m')).toBeTruthy();
    expect(column.getByText('Port:').parentElement!.textContent).toBe('Port: now Port8080 · lead');
    expect(column.queryByText('Extra:')).toBeNull();
    expect(column.queryByText('Seen:')).toBeNull();
    fireEvent.click(column.getByRole('button', { name: '1 more' }));
    expect(column.getByText('Extra:').parentElement!.textContent).toBe('Extra: now ExtraAdded · lead');
  });
});

// @spec WEB-16.9: While the web client shows the agents column, it shall list each agent's card under the agent that started it, with its provider, name, current step and Chat and Terminal switch, the earlier steps of an agent on the stage, and its question with the choices; finished agents shall be folded after the tile that starts a new one unless they wait for the person.
describe('cards', () => {
  const worktree = (extra: Partial<AgentSession> = {}) => row('a', {
    layout: panes(leaf('s-lead', { isBusy: true }), leaf('s-child'), leaf('s-other')), installedAgents: ['claude'],
    agents: [agent('lead', { isPrimary: true, ...extra }), agent('other', { startedBy: 'Planner', requestedModel: 'opus' }), agent('child', { parentAgentID: 'lead', role: 'Reviews each change' }),
      agent('done', { completionID: 'c', sessionName: undefined, result: 'Compared layouts', finishedAt: swiftNow() - 7300 })],
    sidebar: { brief },
  });
  const names = (column: ReturnType<typeof open>) => column.getAllByRole('article').map((card: HTMLElement) => card.getAttribute('aria-label'));

  it('puts an agent under the one that started it and folds finished ones last', () => {
    const column = open(worktree());
    expect(names(column)).toEqual(['lead', 'child', 'other', 'done']);
    expect(column.getByRole('article', { name: 'child' }).style.marginLeft).toBe('12px');
    expect(column.getByText('Agents · 3')).toBeTruthy();
    expect(column.getByText('Started by Planner')).toBeTruthy();
    expect(column.getByText('Requested model opus')).toBeTruthy();
    expect(column.getByText('Reviews each change')).toBeTruthy();
    const done = column.getByRole('article', { name: 'done' });
    expect(done.closest('details')!.open).toBe(false);
    expect(done.textContent).toContain('finished 2h ago');
    expect(done.textContent).toContain('Compared layouts');
    expect(column.getByRole('button', { name: 'New agent' }).compareDocumentPosition(done) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('shows earlier steps on the staged card, with the detail of the one pointed at', () => {
    const milestones = [1, 2, 3, 4].map((step) => point(`Step ${step}`, step * 1000, { completed: `Detail ${step}`, insertions: step * 10, deletions: 1 }));
    const column = open(worktree({ milestones, nowSummary: 'Benchmarking' }));
    const card = within(column.getByRole('article', { name: 'lead' }));
    expect(card.getByText('Benchmarking')).toBeTruthy();
    expect(card.getAllByText(/^Step/).map((step) => step.textContent)).toEqual(['Step 4', 'Step 3']);
    fireEvent.click(card.getByRole('button', { name: '+ 2 earlier' }));
    expect(card.getAllByText(/^Step/)).toHaveLength(4);
    fireEvent.mouseEnter(card.getByText('Step 1').closest('button')!);
    expect(screen.getByRole('tooltip').textContent).toContain('Detail 1');
    fireEvent.mouseLeave(card.getByText('Step 1').closest('button')!);
    expect(screen.queryByRole('tooltip')).toBeNull();
  });

  it('takes the detail away with the step it belongs to', () => {
    const steps = (count: number) => worktree({ nowSummary: 'Benchmarking',
      milestones: Array.from({ length: count }, (_, index) => point(`Step ${index + 1}`, (index + 1) * 1000, { completed: `Detail ${index + 1}` })) });
    const { rerender } = render(<Workspace worktree={steps(4)} focusedSession={null} onFocus={() => {}} />);
    fireEvent.mouseEnter(screen.getByText('Step 3').closest('button')!);
    expect(screen.getByRole('tooltip').textContent).toContain('Detail 3');
    // A new step folds this one away, and an element that is removed reports no mouseleave.
    rerender(<Workspace worktree={steps(5)} focusedSession={null} onFocus={() => {}} />);
    expect(screen.queryByText('Step 3')).toBeNull();
    expect(screen.queryByRole('tooltip')).toBeNull();
  });

  it('answers a question on the card of the agent that asked', () => {
    const recap = { title: 't', completed: 'c', next: '', need: 'Ship now?', options: [{ label: 'Ship' }] };
    const base = worktree();
    const column = open({ ...base, layout: panes(leaf('s-lead'), leaf('s-child')), sidebar: { ...base.sidebar!, paneIDs: { 's-child': 'slot' },
      unseenAgentStop: { agentName: 'Claude', timestamp: 5, paneSlotID: 'slot', recap } } });
    const card = within(column.getByRole('article', { name: 'child' }));
    expect(card.getAllByText('asking you').length).toBeGreaterThan(0);
    expect(column.getByText('1 waiting on you')).toBeTruthy();
    // A drag source would take the mouse from someone selecting the text or their answer.
    expect(card.getByRole('textbox', { name: 'Your answer' }).closest('[draggable]')).toBeNull();
    expect(card.getByRole('button', { name: /^child/ }).closest('[draggable]')).toBeTruthy();
    fireEvent.click(card.getByRole('button', { name: 'Ship' }));
    const [, init] = vi.mocked(fetch).mock.calls.find(([path]) => path === '/host/worktree-management')!;
    expect(JSON.parse(init!.body as string)).toMatchObject({ type: 'answer_request', paneID: 's-child', text: 'Ship' });
  });

  it('shows a result no card can hold above the cards', () => {
    const base = worktree();
    const column = open({ ...base, sidebar: { ...base.sidebar!, unreadAgentNotices: [{ agentName: 'Codex', timestamp: 3, paneSlotID: 'gone', recap: { title: 't', completed: '', next: '', notice: 'Review is ready' } }] } });
    expect(column.getByText('Review is ready').closest('article')).toBeNull();
    expect(column.getByText('1 waiting on you')).toBeTruthy();
  });

  it('stays with a worktree that has only a shell', () => {
    const column = open(row('a', { installedAgents: ['claude'], sidebar: { brief } }));
    expect(column.getByRole('heading', { level: 2 }).textContent).toBe('Faster sync');
    expect(column.getByRole('button', { name: 'New agent' })).toBeTruthy();
  });
});

describe('steps', () => {
  const lead = agent('lead', { isPrimary: true });
  const titles = (steps: ReturnType<typeof stepsOf>) => steps.map(({ title, kind }) => `${kind}: ${title}`);

  it('joins a push to the step it belongs to and gives others their own', () => {
    const history = { forgeEvents: [
      { id: 'f1', kind: 'pushed' as const, timestamp: 1010, number: 7, title: 'Sync', commit: 'abcdef0123', checks: 'failure' },
      { id: 'f2', kind: 'merged' as const, timestamp: 5000, number: 7, title: 'Sync' }] };
    const steps = stepsOf({ ...lead, nowSummary: 'Resting' }, 'idle', { checkpoints: [point('Built', 1000, { insertions: 5 }), point('Not mine', 2000, { agentID: 'x' })], history });
    expect(titles(steps)).toEqual(['code: Built', 'landmark: Merged · #7', 'idle: Resting']);
    expect(steps[0]).toMatchObject({ forge: '↑ abcdef0', checks: 'failure' });
  });

  it('lets the conversation stand in until the lead has reported', () => {
    const history = { inputs: [{ id: 'i', timestamp: 1, text: 'Fix the sync. It is slow.', source: { user: {} } }, { id: 'g', timestamp: 2, text: 'Graftty context', source: { generated: {} } }],
      responses: [{ id: 'r', timestamp: 3, text: 'Looking at v1.2 now.\nMore' }] };
    expect(titles(stepsOf(lead, 'working', { checkpoints: [], history }))).toEqual(['prompt: You: Fix the sync.', 'research: Looking at v1.2 now.', 'working: Working…']);
    expect(stepsOf(agent('child'), 'idle', { checkpoints: [], history })).toEqual([]);
  });

  it('quotes only what the person typed, however the host saved it', () => {
    const quoted = (input: object) => titles(stepsOf(lead, 'working', { checkpoints: [], history: { inputs: [{ id: 'i', timestamp: 1, text: 'Saved text', ...input }] } }));
    expect(quoted({ parts: [{ source: { agent: { _0: 'Lead' } }, text: 'From Lead' }, { source: { user: {} }, text: 'From me' }] })).toEqual(['prompt: You: From me', 'working: Working…']);
    expect(quoted({ source: { agent: {} } })).toEqual(['working: Working…']);
    expect(quoted({})).toEqual(['prompt: You: Saved text', 'working: Working…']);
    expect(quoted({ text: '<graftty-system-message>\nInternal.\n</graftty-system-message>\nTry again.' })).toEqual(['prompt: You: Try again.', 'working: Working…']);
  });

  it('keeps historical counts but drops the live diff after a lead change', () => {
    const former = agent('old', { isPrimary: false, milestones: [point('Built', 1000, { insertions: 12 })] });
    const steps = stepsOf(former, 'working', { checkpoints: [], uncommitted: { insertions: 80, deletions: 20 } });
    expect(steps[0].insertions).toBe(12);
    expect(steps.at(-1)?.live).toBeFalsy();
  });

  it('ends with what the agent does now, once', () => {
    const uncommitted = { insertions: 3, deletions: 1 };
    const steps = stepsOf({ ...lead, nowSummary: 'Built' }, 'working', { checkpoints: [point('Built', 1000)], uncommitted });
    expect(steps).toMatchObject([{ kind: 'working', title: 'Built', insertions: 3, live: true }]);
    expect(stepsOf(lead, 'asking', { checkpoints: [], question: 'Ship?' }).at(-1)).toMatchObject({ kind: 'asking', title: 'Ship?' });
    expect(stepsOf(lead, 'finished', { checkpoints: [point('Built', 1000)] })).toEqual([]);
  });

  it('keeps every agent when parents form a loop, and measures lines on a log scale', () => {
    expect(treeOf(['a', 'b', 'c'], (id) => ({ a: 'b', b: 'a' })[id])).toEqual([{ id: 'c', depth: 0 }, { id: 'a', depth: 0 }, { id: 'b', depth: 1 }]);
    expect([999, 1000, 1240, 12_345].map(compact)).toEqual(['999', '1k', '1.2k', '12.3k']);
    expect(meterOf({ id: '', kind: 'code', title: '', insertions: 3, deletions: 1 }, 5000)).toMatchObject({ added: 0.75 });
    expect(meterOf({ id: '', kind: 'code', title: '', insertions: 5000 }, 5000).fill).toBe(1);
  });
});

it('names an agent by what it does rather than by its provider', () => {
  const named = (extra: Partial<AgentSession>, title?: string) => agentName(agent('x', extra), title);
  expect(named({ name: 'Reviewer' }, 'claude')).toBe('Reviewer');
  expect(named({ name: 'claude-2', suggestedName: 'Sync fixer' }, 'Fix sync')).toBe('Sync fixer');
  expect(named({ name: 'Agent 4' }, '✳ Fix scripts/bundle.sh')).toBe('Fix scripts/bundle.sh');
  expect(named({ name: 'claude', isPrimary: true }, 'graftty — zsh')).toBe('Lead');
  expect(named({ name: '' }, 'claude')).toBe('Claude');
});
