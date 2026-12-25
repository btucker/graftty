import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import commands from '../../../Tests/GrafttyProtocolTests/Fixtures/web-host-commands.json';
import { Sidebar, type SidebarProps } from '../layout/Sidebar';
import { agent, leaf, row } from '../testRows';
import type { WorktreePanes } from '../paneTypes';
import { drawingURL } from './WorktreeIcon';
import { Workspace } from './Workspace';

vi.mock('../components/TerminalPane', () => ({
  TerminalPane: (p: { sessionName: string; autoFocus?: boolean }) =>
    <div data-testid="terminal" data-autofocus={p.autoFocus}>{`terminal ${p.sessionName}`}</div>,
}));
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { agentID: string }) => <div>{`chat ${p.agentID}`}</div> }));

let sent: { path: string; body: Record<string, unknown> }[] = [];
let reply: (body: Record<string, unknown>) => object = () => ({ type: 'ok' });
beforeEach(() => {
  sent = [];
  reply = () => ({ type: 'ok' });
  vi.stubGlobal('fetch', vi.fn(async (path: string, init: { body: string }) => {
    const body = JSON.parse(init.body) as Record<string, unknown>;
    sent.push({ path, body });
    return new Response(JSON.stringify(reply(body)));
  }));
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); localStorage.clear(); });

function showSidebar(...worktrees: WorktreePanes[]) {
  const onSelectPane = vi.fn();
  const props = (list: WorktreePanes[]): SidebarProps => ({ groups: [{ key: 'repo', repoDisplayName: 'repo', host: null, worktrees: list }],
    selectedPath: null, focusedSessionName: null, onSelectWorktree: vi.fn(), onSelectPane });
  const view = render(<Sidebar {...props(worktrees)} />);
  return { onSelectPane, poll: (...next: WorktreePanes[]) => view.rerender(<Sidebar {...props(next)} />) };
}
const chooseAction = (name: string, item: string) => {
  fireEvent.click(screen.getByRole('button', { name: `Actions for ${name}` }));
  fireEvent.click(screen.getByRole('menuitem', { name: item }));
};
const keysOf = (type: string, list: object[] = commands.worktree) =>
  Object.keys(list.find((command) => (command as { type: string }).type === type)!).sort();

describe('Needs you', () => {
  const asking = row('a', {
    layout: leaf('s1'),
    sidebar: { paneIDs: { s1: 'slot-1' }, unseenAgentStop: { agentName: 'Claude', timestamp: 5, paneSlotID: 'slot-1', recap: {
      title: 't', completed: 'c', next: '', need: 'Ship now?', catchUp: 'Tests pass.', options: [{ label: 'Ship', cost: 'Now', suggested: true }, { label: 'Wait' }] } } },
  });

  // @spec WEB-10.5: While an agent has an unanswered question, the web client shall list its worktree first under Needs you with the question, its background and its choices, and shall send a chosen or typed answer to the pane that asked.
  it('sends a chosen or typed answer to the pane that asked', async () => {
    showSidebar(asking);
    const card = within(screen.getByRole('article'));
    expect(card.getByText('Tests pass.')).toBeTruthy();
    fireEvent.click(card.getByRole('button', { name: /Ship/ }));
    const occurrence = { timestamp: 5, timestampExact: 5, text: 'Claude stopped', source: 'agentStop' };
    expect(sent).toEqual([{ path: '/host/worktree-management', body: { type: 'answer_request', worktreeID: '/r/a', paneID: 's1', occurrence, text: 'Ship' } }]);
    expect(Object.keys(sent[0].body).sort()).toEqual(keysOf('answer_request'));
    const field = card.getByRole('textbox') as HTMLInputElement;
    await waitFor(() => expect(field.disabled).toBe(false));
    fireEvent.change(field, { target: { value: 'After lunch' } });
    fireEvent.submit(field.form!);
    expect(sent[1].body.text).toBe('After lunch');
  });

  it('lists a waiting worktree once, unless it is pinned', () => {
    const pinned = { ...asking, path: '/r/p', displayName: 'p', sidebar: { ...asking.sidebar!, isPinned: true } };
    showSidebar(asking, pinned);
    expect(screen.getAllByRole('article')).toHaveLength(2);
    expect(screen.queryByRole('button', { name: 'Actions for a' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Actions for p' })).toBeTruthy();
  });

  // @spec WEB-16.6: While the web client lists one project, it shall show the project's pinned worktrees above Needs you; while it lists several, it shall show Needs you first.
  it('puts pinned worktrees above Needs you', () => {
    const pinned = row('p', { sidebar: { isPinned: true } });
    showSidebar(asking, pinned);
    const order = screen.getAllByRole('heading').map((heading) => heading.textContent);
    expect(order.indexOf('Pinned')).toBeGreaterThanOrEqual(0);
    expect(order.indexOf('Pinned')).toBeLessThan(order.indexOf('Needs you'));
  });

  it('keeps a typed answer and says why when the host refuses it', async () => {
    reply = () => ({ type: 'error', code: 'stale', message: 'The agent moved on', forceAllowed: false });
    showSidebar(asking);
    const field = screen.getByRole('textbox', { name: 'Your answer' }) as HTMLInputElement;
    fireEvent.change(field, { target: { value: 'Yes' } });
    fireEvent.submit(field.form!);
    expect((await screen.findByRole('alert')).textContent).toBe('The agent moved on');
    expect(field.value).toBe('Yes');
  });

  it('keeps a typed answer while a search brings in other projects', () => {
    const own = { key: 'repo', repoDisplayName: 'repo', host: null, worktrees: [asking] };
    const other = { key: 'other', repoDisplayName: 'other repo', host: null, worktrees: [row('z', { repoDisplayName: 'other repo' })] };
    render(<Sidebar groups={[own]} searchGroups={[own, other]} selectedPath={null} focusedSessionName={null} onSelectWorktree={vi.fn()} onSelectPane={vi.fn()} />);
    const field = () => screen.getByRole('textbox', { name: 'Your answer' }) as HTMLInputElement;
    const search = (value: string) => fireEvent.change(screen.getByRole('searchbox'), { target: { value } });
    fireEvent.change(field(), { target: { value: 'After lunch' } });
    search('repo');
    expect(screen.getByRole('heading', { name: 'other repo' })).toBeTruthy();
    expect(field().value).toBe('After lunch');
    search('');
    expect(field().value).toBe('After lunch');
  });

  it('does not carry a typed answer over to the next question', () => {
    const { poll } = showSidebar(asking);
    fireEvent.change(screen.getByRole('textbox', { name: 'Your answer' }), { target: { value: 'Yes, delete it' } });
    const stop = asking.sidebar!.unseenAgentStop!;
    poll({ ...asking, sidebar: { ...asking.sidebar!, unseenAgentStop: { ...stop, timestamp: 9, recap: { ...stop.recap!, need: 'Drop the table?' } } } });
    expect(screen.getByText('Drop the table?')).toBeTruthy();
    expect((screen.getByRole('textbox', { name: 'Your answer' }) as HTMLInputElement).value).toBe('');
  });

  it('opens the terminal for a prompt only the provider can take', () => {
    const { onSelectPane } = showSidebar(row('b', { layout: leaf('s2', { attentionText: 'Allow edit?', attentionSource: 'agentStop' }) }));
    expect(screen.queryByRole('textbox', { name: 'Your answer' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Open' }));
    expect(onSelectPane).toHaveBeenCalledWith('/r/b', 's2');
  });
});

// @spec WEB-10.9: While listing a repository's worktrees, the web client shall group them as Pinned, Working, Recent, Blocked and Archive with the Mac sidebar's rules, omit empty groups, and collapse Blocked and Archive until opened or searched.
it('groups worktrees, collapses the archive and opens it for a search', () => {
  showSidebar(row('main', { isMainCheckout: true }), row('fresh'), row('old', { sidebar: { queue: { archived: {} } } }));
  expect(screen.getAllByRole('heading', { level: 3 }).map((heading) => heading.textContent)).toEqual(['Pinned', 'Recent']);
  const archive = () => screen.getByText('old').closest('details')!;
  expect(archive().open).toBe(false);
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: 'OLD' } });
  expect(archive().open).toBe(true);
  expect(screen.queryByText('fresh')).toBeNull();
});

// @spec WEB-10.8: When a person opens a worktree's menu in the web client, the application shall offer to rename it and, for a linked worktree, to pin, block, archive and delete it, using the same host commands as a paired device.
describe('worktree menu', () => {
  it('offers only a rename for the main checkout', () => {
    showSidebar(row('main', { isMainCheckout: true }));
    fireEvent.click(screen.getByRole('button', { name: 'Actions for main' }));
    expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual(['Rename…']);
  });

  it('archives, pins and renames with the host commands', async () => {
    showSidebar(row('a'));
    chooseAction('a', 'Archive');
    chooseAction('a', 'Pin');
    chooseAction('a', 'Rename…');
    fireEvent.change(screen.getByRole('textbox', { name: 'Name' }), { target: { value: ' better ' } });
    await waitFor(() => expect((screen.getByRole('button', { name: 'Rename' }) as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(screen.getByRole('button', { name: 'Rename' }));
    expect(sent.map((call) => call.body)).toEqual([
      { type: 'set_worktree_queue', repositoryID: '/r', worktreeID: '/r/a', entryID: 'entry-a', queueAction: { archive: {} } },
      { type: 'set_worktree_pinned', repositoryID: '/r', worktreeID: '/r/a', isPinned: true },
      { type: 'rename', worktreeID: '/r/a', name: 'better' },
    ]);
    for (const { body } of sent) expect(Object.keys(body).sort()).toEqual(keysOf(body.type as string));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('keeps a dialog open when the worktree moves to another section', () => {
    const { poll } = showSidebar(row('a'));
    chooseAction('a', 'Rename…');
    fireEvent.change(screen.getByRole('textbox', { name: 'Name' }), { target: { value: 'better' } });
    poll(row('a', { layout: leaf('s-a', { isBusy: true }) }));
    expect(screen.getByRole('heading', { level: 3 }).textContent).toBe('Working');
    expect((screen.getByRole('textbox', { name: 'Name' }) as HTMLInputElement).value).toBe('better');
  });

  it('deletes with force only after showing what would be lost', async () => {
    reply = (body) => (body.force
      ? { type: 'deleted', dismissed: false }
      : { type: 'error', code: 'dirty', message: 'dirty', forceAllowed: true, shortStatus: ' M a.ts' });
    showSidebar(row('a'));
    chooseAction('a', 'Delete…');
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Delete anyway' }));
    expect(screen.getByText('M a.ts')).toBeTruthy();
    expect(sent.map((call) => call.body.force)).toEqual([false, true]);
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });
});

describe('Workspace', () => {
  const wt = row('a', {
    layout: { kind: 'split', direction: 'horizontal', ratio: 0.5, left: leaf('s-one'),
      right: { kind: 'split', direction: 'vertical', ratio: 0.5, left: leaf('s-two'), right: leaf('zsh') } },
    agents: [agent('one'), agent('two')], installedAgents: ['claude', 'codex'],
  });
  const show = (worktree = wt, focusedSession: string | null = null) => {
    const onFocus = vi.fn();
    const view = render(<Workspace worktree={worktree} focusedSession={focusedSession} onFocus={onFocus} />);
    return { onFocus, focus: (session: string) => view.rerender(<Workspace worktree={worktree} focusedSession={session} onFocus={onFocus} />) };
  };
  const terminals = () => screen.queryAllByTestId('terminal').map((element) => element.textContent);

  // @spec WEB-10.10: While a worktree has agents, the web client shall first show one agent on the stage, list every agent in a column beside it, keep shells in a terminal drawer, and remember per agent whether it is shown as Chat or as its terminal.
  it('stages one agent, opens shells in the drawer and remembers Chat', () => {
    const { onFocus, focus } = show();
    expect(terminals()).toEqual(['terminal s-one']);
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    expect(onFocus).toHaveBeenLastCalledWith('zsh');
    expect(terminals()).toEqual(['terminal s-one', 'terminal zsh']);
    fireEvent.click(within(screen.getByRole('complementary', { name: 'Agents' })).getByRole('button', { name: /^two/ }));
    focus('s-two');
    fireEvent.click(within(screen.getByRole('article', { name: 'two' })).getByRole('button', { name: 'Chat' }));
    expect(screen.getByText('chat two')).toBeTruthy();
    cleanup();
    show(wt, 's-two');
    expect(screen.getByText('chat two')).toBeTruthy();
  });

  it('keeps the agent chosen in the sidebar on the stage when a shell is opened', () => {
    const { focus } = show(wt, 's-two');
    expect(terminals()).toEqual(['terminal s-two']);
    focus('zsh');
    expect(terminals()).toEqual(['terminal s-two', 'terminal zsh']);
    // The drawer stays open when the stage takes the focus back, until it is closed.
    focus('s-two');
    expect(terminals()).toEqual(['terminal s-two', 'terminal zsh']);
    fireEvent.click(within(screen.getByRole('banner')).getByRole('button', { name: 'Terminal', pressed: true }));
    expect(terminals()).toEqual(['terminal s-two']);
  });

  it('gives the keyboard to an open pane once the focused one has closed', () => {
    const split = row('a', { layout: { kind: 'split', direction: 'horizontal', ratio: 0.5, left: leaf('sh-1'), right: leaf('sh-2') } });
    show(split, 'sh-2');
    expect(JSON.parse(localStorage.getItem('graftty.workspace./r/a')!).layout.selectedTerminal).toBe('sh-2');
    cleanup();
    localStorage.clear();
    show(split, 'closed');
    const focused = screen.getAllByTestId('terminal').filter((element) => element.dataset.autofocus === 'true');
    expect(focused.map((element) => element.textContent)).toEqual(['terminal sh-1']);
  });

  // @spec WEB-10.11: When a person closes a pane in the web client while something runs in it, the application shall ask before stopping it.
  it('asks before closing a pane that is running something', async () => {
    reply = (body) => (body.confirmIfRunning ? { ok: false, code: 'running-process', message: 'busy' } : { ok: true });
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Arrange one' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Close agent' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Close pane' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(sent.map((call) => call.body)).toEqual([
      { type: 'close', target: 's-one', confirmIfRunning: true }, { type: 'close', target: 's-one' },
    ]);
  });

  it('adds an agent and a terminal, then focuses each', async () => {
    reply = (body) => (body.type === 'add_agent' ? { type: 'created', worktreeID: '/r/a', paneID: 's-new' } : { ok: true, createdSessionName: 'sh-new' });
    const { onFocus } = show();
    fireEvent.click(screen.getByRole('button', { name: 'New agent' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Codex' }));
    await waitFor(() => expect(onFocus).toHaveBeenCalledWith('s-new'));
    expect(sent[0].body).toMatchObject({ type: 'add_agent', provider: 'codex' });
    expect(Object.keys(sent[0].body).sort()).toEqual(keysOf('add_agent'));
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    fireEvent.click(screen.getByRole('button', { name: 'New terminal' }));
    await waitFor(() => expect(onFocus).toHaveBeenCalledWith('sh-new'));
    expect(sent[1].body).toEqual({ type: 'split', target: 'zsh', direction: 'vertical' });
  });

  it('starts a worktree that is not running', async () => {
    show(row('a', { state: 'closed', layout: null }));
    fireEvent.click(screen.getByRole('button', { name: 'Start' }));
    expect(sent[0].body).toEqual({ type: 'open', worktreeID: '/r/a' });
  });
});

it('paints a drawing in the worktree colours and makes it a standalone image', () => {
  const url = drawingURL("<svg viewBox='0 0 96 64'><path fill='primary' stroke=\"ink\" d='M0 0'/></svg>", 120);
  const svg = decodeURIComponent(url.slice(url.indexOf(',') + 1));
  expect(svg).toContain('xmlns="http://www.w3.org/2000/svg"');
  expect(svg).toContain("fill='oklch(0.6 0.15 120)'");
  expect(svg).toContain('stroke="#24242c"');
});
