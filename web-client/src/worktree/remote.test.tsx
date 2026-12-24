import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { groupByRepo } from '../hooks/useWorktreePanes';
import { Sidebar } from '../layout/Sidebar';
import type { CloudAgent, WorktreePanes } from '../paneTypes';
import { agent, leaf, row } from '../testRows';
import { Workspace } from './Workspace';

vi.mock('../components/TerminalPane', () => ({ TerminalPane: (p: { sessionName: string }) => <div data-testid="terminal">{p.sessionName}</div> }));
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { worktreePath: string }) => <div data-testid="chat">{p.worktreePath}</div> }));

const sent: unknown[] = [];
let reply: object = { type: 'ok' };
beforeEach(() => {
  sent.length = 0;
  reply = { type: 'ok' };
  vi.stubGlobal('fetch', vi.fn(async (_: string, init: { body: string }) => {
    sent.push(JSON.parse(init.body));
    return new Response(JSON.stringify(reply));
  }));
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); localStorage.clear(); });

const host = (value: string, deviceLabel: string, relayDepth: number) => ({ deviceID: { value }, deviceLabel, relayDepth });
const on = (id: string, label: string, name: string, extra: Partial<WorktreePanes> = {}) => row(`${id}-${name}`, {
  displayName: name, origin: host(id, label, id === 'here' ? 0 : 1), ...extra,
  sidebar: { id: `${id}:repo:${name}`, projectID: `${id}:repo`, ...extra.sidebar },
});
const cloud = (name: string, extra: Partial<CloudAgent> = {}, repo = 'Team') => row(name, {
  path: `graftty-cloud://cloud-1/${name}`, repoDisplayName: repo, repositoryID: 'cloud-1:c', displayBranch: '', layout: null,
  origin: host('cloud-1', 'Team', 0), sidebar: { id: `cloud-1:${name}`, projectID: 'cloud-1:c', emoji: '☁️' },
  cloud: { provider: 'claude', phase: 'finished', isPaused: false, ...extra },
});
const show = (...worktrees: WorktreePanes[]) => render(
  <Sidebar groups={groupByRepo(worktrees)} selectedPath={null} focusedSessionName={null} onSelectWorktree={vi.fn()} onSelectPane={vi.fn()} />);
const headings = () => screen.getAllByRole('heading', { level: 2 }).map((heading) => heading.textContent);
const open = (worktree: WorktreePanes) => render(<Workspace worktree={worktree} focusedSession={null} onFocus={vi.fn()} />);

// @spec WEB-12.4: While worktrees from several hosts are listed, the web client shall group them by project and host, name the host beside each project that is not on this Mac, and find them by host name in a search.
describe('hosts in the sidebar', () => {
  it('keeps the same repository on two hosts apart', () => {
    show(on('here', 'Mac', 'a'), on('studio', 'Studio', 'b'), on('attic', 'Attic', 'c'), on('here', 'Mac', 'd'));
    expect(headings()).toEqual(['repo', 'repo Studio', 'repo Attic']);
    expect(within(screen.getAllByRole('heading', { level: 2 })[0].parentElement!).getAllByRole('button', { name: /^Actions/ })).toHaveLength(2);
    fireEvent.change(screen.getByRole('searchbox'), { target: { value: 'studio' } });
    expect(headings()).toEqual(['repo Studio']);
  });

  it('names a cloud connection once', () => {
    show(cloud('one'), cloud('two', {}, 'app'));
    expect(headings()).toEqual(['Team']);
    cleanup();
    show(cloud('two', {}, 'app'));
    expect(headings()).toEqual(['app Team']);
  });
});

it('names a worktree on another Mac where an agent can be added', () => {
  open(on('studio', 'Studio', 'pears', { path: 'relay-worktree-Zm9v', layout: leaf('s1'), installedAgents: ['claude'] }));
  expect(screen.getByRole('button', { name: 'New agent' }).textContent).toBe('Add agent to pears');
});

// @spec WEB-12.5: While a worktree is on another Mac, the web client shall show its ports without a link and say that they open from that Mac, because this Mac does not serve them.
it('does not link the ports of a worktree on another Mac', () => {
  const ports = [{ host: '0.0.0.0', port: 3000, processName: 'node', scope: 'lan' as const }];
  open(on('studio', 'Studio', 'b', { ports }));
  expect(screen.queryByRole('link')).toBeNull();
  expect(screen.getByText('node :3000').title).toBe('Open this port from Studio. This Mac does not serve it.');
  cleanup();
  open(on('here', 'Mac', 'a', { ports }));
  expect(screen.getByRole('link', { name: 'node :3000' })).toBeTruthy();
});

it('offers Chat for an agent on another Mac', () => {
  open(on('studio', 'Studio', 'b', { layout: leaf('relay-pane-1'), agents: [agent('x', { sessionName: 'relay-pane-1' })] }));
  expect(screen.getByTestId('terminal').textContent).toBe('relay-pane-1');
  fireEvent.click(screen.getByRole('button', { name: 'Chat' }));
  expect(screen.getByTestId('chat').textContent).toBe('/r/studio-b');
});

// @spec WEB-12.6: While the agents column shows a worktree whose history its host keeps back, the web client shall ask that host for the history and show it.
it('asks the other Mac for the history it left out', async () => {
  const brief = { title: 'Fix', completed: 'Done', next: '', decisions: [], updatedAt: 1, history: [] };
  reply = { type: 'worktree_detail', detailResult: { kind: 'detail', detail: { revision: 'r1',
    briefHistory: [{ id: '1', timestamp: 5, title: 'Found the cause', completed: '', decisions: [] }] } } };
  open(on('studio', 'Studio', 'b', { sidebar: { id: 'i', projectID: 'p', brief, detailRevision: 'r1' } }));
  await waitFor(() => expect(screen.getByText('Found the cause')).toBeTruthy());
  expect(sent).toEqual([{ type: 'worktree_detail', worktreeID: '/r/studio-b' }]);
});

it('asks for the history again when the other Mac could not be reached', async () => {
  vi.useFakeTimers();
  try {
    const answer = { type: 'worktree_detail', detailResult: { kind: 'detail', detail: { revision: 'r1',
      briefHistory: [{ id: '1', timestamp: 5, title: 'Found the cause', completed: '', decisions: [] }] } } };
    reply = { type: 'error', code: 'not-found', message: 'This worktree’s Mac is not connected.', forceAllowed: false };
    const brief = { title: 'Fix', completed: 'Done', next: '', decisions: [], updatedAt: 1, history: [] };
    open(on('studio', 'Studio', 'b', { sidebar: { id: 'i', projectID: 'p', brief, detailRevision: 'r1' } }));
    await act(() => vi.advanceTimersByTimeAsync(0));
    expect(sent).toHaveLength(1);
    reply = answer;
    await act(() => vi.advanceTimersByTimeAsync(60_000));
    expect(screen.getByText('Found the cause')).toBeTruthy();
    expect(sent).toHaveLength(2);
    cleanup();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(sent).toHaveLength(2);
  } finally {
    vi.useRealTimers();
  }
});

describe('cloud agents', () => {
  const later = Date.now() / 1000 - 978_307_200 + 3600;

  // @spec WEB-12.7: While cloud agents are listed, the web client shall show each one's state in the Mac sidebar's words, list those that wait for the person under Needs you, and show an agent whose connection failed as not connected.
  it('shows what each one is doing', () => {
    show(cloud('w', { phase: 'working' }), cloud('f'), cloud('e', { phase: 'ended' }), cloud('p', { isPaused: true }),
      cloud('n', { nextRun: later }), cloud('u', { phase: 'working', isUnavailable: true }));
    expect(screen.queryByText('Needs you')).toBeNull();
    const text = (name: string) => screen.getByText(name).closest('.wt-body')?.querySelector('.wt-status')?.textContent;
    expect(text('w')).toBe('Working');
    expect(text('f')).toBe('Finished');
    expect(text('e')).toBe('Ended');
    expect(text('p')).toBe('Schedule paused');
    expect(text('n')).toMatch(/^Next run /);
    expect(text('u')).toBe('Not connected');
    expect(within(screen.getByRole('heading', { name: 'Working' }).parentElement!).getAllByRole('button', { name: /^Actions/ })).toHaveLength(1);
  });

  it('lists waiting ones under Needs you', () => {
    show(cloud('a', { phase: 'needsApproval' }), cloud('b', { phase: 'budgetReached' }), cloud('c', { problem: 'A run couldn’t start' }),
      cloud('d', { phase: 'needsApproval', isUnavailable: true }));
    expect(screen.getAllByRole('article').map((card) => within(card).getByText(/approval|limit|start/).textContent))
      .toEqual(['Waiting for your approval', 'Reached its spending limit', 'A run couldn’t start']);
    expect(screen.queryByRole('button', { name: 'Dismiss' })).toBeNull();
  });

  // @spec WEB-12.8: When a person opens a cloud agent in the web client, the application shall show its conversation and explain that it has no terminal, and its menu shall offer to rename, pin and hide it.
  it('opens as a conversation without terminal controls', () => {
    open(cloud('a'));
    expect(screen.getByTestId('chat').textContent).toBe('graftty-cloud://cloud-1/a');
    expect(screen.getByText('This agent runs in the cloud, so it has no terminal.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Terminal|Agent$/ })).toBeNull();
  });

  it('renames, pins and hides', async () => {
    show(cloud('a'));
    const choose = (item: string) => {
      fireEvent.click(screen.getByRole('button', { name: 'Actions for a' }));
      fireEvent.click(screen.getByRole('menuitem', { name: item }));
    };
    const worktreeID = 'graftty-cloud://cloud-1/a';
    choose('Pin');
    choose('Hide');
    await waitFor(() => expect(sent).toEqual([
      { type: 'set_worktree_pinned', repositoryID: 'cloud-1:c', worktreeID, isPinned: true },
      { type: 'delete', worktreeID, force: false },
    ]));
    choose('Rename…');
    fireEvent.change(screen.getByRole('textbox', { name: 'Name' }), { target: { value: 'Triage' } });
    fireEvent.click(screen.getByRole('button', { name: 'Rename' }));
    await waitFor(() => expect(sent[2]).toEqual({ type: 'rename', worktreeID, name: 'Triage' }));
    fireEvent.click(screen.getByRole('button', { name: 'Actions for a' }));
    expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual(['Rename…', 'Pin', 'Hide']);
  });
});
