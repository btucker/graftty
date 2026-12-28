import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import type { WorktreePanesState } from '../hooks/useWorktreePanes';
import type { WorktreePanes } from '../paneTypes';
import { agent, leaf, row } from '../testRows';

const params = { name: 's-one', path: '' };
vi.mock('@tanstack/react-router', () => ({
  useNavigate: () => () => {}, useParams: () => params,
  Link: ({ to, ...props }: { to: string }) => <a href={to} {...props} />,
  Navigate: ({ to }: { to: string }) => <div>navigate to {to}</div>,
}));
const attached: string[] = [];
vi.mock('../components/TerminalPane', async () => {
  const { useEffect } = await import('react');
  return { TerminalPane: ({ sessionName }: { sessionName: string }) => {
    useEffect(() => { attached.push(sessionName); }, [sessionName]);
    return <div>{`terminal ${sessionName}`}</div>;
  } };
});
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { agentID: string }) => <div>{`chat ${p.agentID}`}</div> }));
const commands: { worktreeID: string; type: string; occurrence?: { timestamp?: number } }[] = [];
vi.mock('../host', async (original) => ({
  ...(await original<typeof import('../host')>()),
  worktreeCommand: async (command: (typeof commands)[number]) => { commands.push(command); return { type: 'ok' }; },
}));
let state: WorktreePanesState;
vi.mock('../hooks/useWorktreePanes', () => ({ useWorktreePanes: () => state }));
import { SessionPage } from './session.$name';
import { WorktreeDetailPage } from './worktree.$path';

beforeEach(() => { attached.length = 0; commands.length = 0; params.name = 's-one'; state = { kind: 'loading' }; });
afterEach(() => { cleanup(); localStorage.clear(); vi.unstubAllGlobals(); });

it('opens an agent shown as Chat without first attaching its terminal', () => {
  localStorage.setItem('graftty.workspace./r/a', JSON.stringify({ chat: ['s-one'] }));
  const view = render(<SessionPage />);
  const worktree = row('a', { layout: { kind: 'leaf', sessionName: 's-one', title: '', attentionText: null, isBusy: false, attentionSource: null }, agents: [agent('one')] });
  state = { kind: 'ready', groups: [], worktrees: [worktree] };
  view.rerender(<SessionPage />);
  expect(screen.getByText('chat one')).toBeTruthy();
  expect(attached).toEqual([]);
});

it('still attaches a session when the worktree list cannot be loaded', () => {
  state = { kind: 'error', message: 'offline' };
  render(<SessionPage />);
  expect(attached).toEqual(['s-one']);
});

const withAgent = (name: string, id: string, stopped?: { timestamp: number; need?: string }) => row(name, {
  layout: leaf(`s-${id}`), agents: [agent(id)],
  sidebar: stopped ? { unseenAgentStop: { agentName: 'Claude', timestamp: stopped.timestamp,
    recap: { title: '', completed: 'Done', next: '', need: stopped.need } } } : {},
});
const ready = (...worktrees: WorktreePanes[]): WorktreePanesState => ({ kind: 'ready', groups: [], worktrees });

// @spec WEB-10.14: When a person opens a shell at phone width, the web client shall offer a way back to the worktree list and a separate command to close the terminal and return to that list on success.
it('keeps a busy terminal open until confirmed, then returns to worktrees', async () => {
  state = ready(row('one'));
  const sent: unknown[] = [];
  vi.stubGlobal('fetch', vi.fn(async (_url, init) => {
    const command = JSON.parse(init.body);
    sent.push(command);
    return Response.json(command.confirmIfRunning ? { ok: false, code: 'running-process', message: 'vim is still running.' } : { ok: true });
  }));
  render(<SessionPage />);
  expect(screen.getByRole('link', { name: 'Back to worktrees' }).getAttribute('href')).toBe('/');
  fireEvent.click(screen.getByRole('button', { name: 'Close terminal' }));
  expect(await screen.findByText('vim is still running.')).toBeTruthy();
  fireEvent.click(await screen.findByRole('button', { name: 'Cancel' }));
  expect(screen.getByText('terminal s-one')).toBeTruthy();
  const guarded = { type: 'close', target: 's-one', confirmIfRunning: true };
  expect(sent).toEqual([guarded]);
  fireEvent.click(screen.getByRole('button', { name: 'Close terminal' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Close pane' }));
  expect(await screen.findByText('navigate to /')).toBeTruthy();
  expect(sent).toEqual([guarded, guarded, { type: 'close', target: 's-one' }]);
});

// @spec WEB-10.13: While the software keyboard covers part of a phone's screen, the web client shall keep an agent's page, with its terminal or its Chat composer, inside the part that remains visible.
it('keeps the agent page above the software keyboard', () => {
  const visible = Object.assign(new EventTarget(), { width: 390, height: 640 });
  vi.stubGlobal('visualViewport', visible);
  state = ready(withAgent('a', 'one'));
  const { container } = render(<SessionPage />);
  const page = container.querySelector<HTMLElement>('.compact-session')!;
  expect(page.style.height).toBe('640px');
  visible.height = 300;
  act(() => { visible.dispatchEvent(new Event('resize')); });
  expect(page.style.height).toBe('300px');
});

it('marks a finished turn seen once the person opens another worktree on a phone', () => {
  const a = withAgent('a', 'one', { timestamp: 10 });
  const b = withAgent('b', 'two', { timestamp: 20, need: 'Ship it?' });
  state = ready(a, b);
  render(<SessionPage />).unmount();
  expect(commands).toEqual([]);

  // The turn that finished after the visit has not been seen.
  state = ready(withAgent('a', 'one', { timestamp: 30 }), b);
  params.path = encodeURIComponent('/r/b');
  render(<WorktreeDetailPage />).unmount();
  expect(commands).toEqual([expect.objectContaining({ type: 'acknowledge_occurrence', worktreeID: '/r/a',
    occurrence: expect.objectContaining({ timestamp: 10 }) })]);

  // B asked something, so it stays until it is answered or dismissed.
  render(<SessionPage />);
  expect(commands).toHaveLength(1);
});
