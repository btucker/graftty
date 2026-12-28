import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useState } from 'react';
import { act, cleanup, createEvent, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { agent, leaf, row } from '../testRows';
import type { AgentSession, PaneLayoutNode, WorktreePanes } from '../paneTypes';
import { Workspace } from './Workspace';

vi.mock('../components/TerminalPane', () => ({
  TerminalPane: (p: { sessionName: string; autoFocus?: boolean }) => <div data-testid="terminal" data-focus={p.autoFocus}>{p.sessionName}</div>,
}));
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { agentID: string }) => <div>{`chat ${p.agentID}`}</div> }));
let rows: WorktreePanes[] = [];
vi.mock('../hooks/useWorktreePanes', () => ({ useWorktreePanes: () => ({ kind: 'ready', worktrees: rows, groups: [] }) }));
vi.mock('@tanstack/react-router', () => ({
  useParams: () => ({ name: 's-two' }), Link: (p: { children: unknown }) => <a href="/">{p.children as string}</a>,
}));

import { SessionPage } from '../routes/session.$name';

const SIZE = { width: 1000, height: 600 };
beforeEach(() => {
  vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ ok: true, createdSessionName: 'sh-new' }))));
  vi.spyOn(HTMLElement.prototype, 'clientWidth', 'get').mockReturnValue(SIZE.width);
  vi.spyOn(HTMLElement.prototype, 'clientHeight', 'get').mockReturnValue(SIZE.height);
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockReturnValue({ left: 0, top: 0, x: 0, y: 0, right: 100, bottom: 60, width: 100, height: 60 } as DOMRect);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); localStorage.clear(); });

const panes = (names: string[]) => names.slice(1).reduce<PaneLayoutNode>(
  (left, name) => ({ kind: 'split', direction: 'horizontal', ratio: 0.5, left, right: leaf(name) }), leaf(names[0]));
const worktree = (ids: string[], extra: Partial<WorktreePanes> = {}, details: Partial<AgentSession> = {}) => row('a', {
  layout: panes([...ids.map((id) => `s-${id}`), 'zsh']), agents: ids.map((id) => agent(id, details)), installedAgents: ['claude'], ...extra,
});

/** Holds the focused session as DesktopShell does. */
function Host({ worktree: shown, focus }: { worktree: WorktreePanes; focus: string | null }) {
  const [session, setSession] = useState(focus);
  return <><output aria-label="focus">{session}</output><Workspace worktree={shown} focusedSession={session} onFocus={setSession} /></>;
}
function show(shown = worktree(['one', 'two', 'three']), focus: string | null = null) {
  const view = render(<Host worktree={shown} focus={focus} />);
  return { update: (next: WorktreePanes) => view.rerender(<Host worktree={next} focus={focus} />) };
}
const terminals = () => screen.queryAllByTestId('terminal').map((element) => element.textContent);
const keyboard = () => screen.queryAllByTestId('terminal').filter((element) => element.dataset.focus === 'true').map((element) => element.textContent);
const stagePane = (name: string) => screen.getByRole('region', { name });
const gallery = () => within(screen.getByRole('complementary', { name: 'Agents' }));
const tile = (name: string) => gallery().getByRole('button', { name: new RegExp(`^${name}`) });
const card = (name: string) => gallery().getByRole('article', { name });
const choose = (name: string, item: string) => {
  fireEvent.click(gallery().getByRole('button', { name: `Arrange ${name}` }));
  fireEvent.click(screen.getByRole('menuitem', { name: item }));
};
const frame = (name: string) => { const { left, top, width, height } = stagePane(name).style; return { left, top, width, height }; };

// jsdom has no DragEvent, so the pointer position is added by hand.
const dragOnto = (source: Element, target: () => Element, x: number, y: number, drop = true) => {
  const dataTransfer = { setData: vi.fn(), effectAllowed: '', dropEffect: '' };
  fireEvent.dragStart(source, { dataTransfer });
  const at = (type: 'dragOver' | 'drop') => fireEvent(target(), Object.assign(createEvent[type](target(), { dataTransfer }), { clientX: x, clientY: y }));
  at('dragOver');
  if (drop) { at('drop'); fireEvent.dragEnd(source); }
};
const dropZone = (name: string) => () => within(stagePane(name)).getByTestId('stage-drop');

// @spec WEB-13.2: When a person drops an agent or a shell on a stage pane, or chooses the same place from its menu, the web client shall show it beside that pane on the dropped side, or in that pane when dropped on its centre, with each stage pane as its own live terminal or chat.
describe('side by side', () => {
  it('splits the stage on the side a tile is dropped', () => {
    show();
    dragOnto(tile('two'), dropZone('one'), 90, 30);
    expect(terminals()).toEqual(['s-one', 's-two']);
    expect(frame('one')).toEqual({ left: '0%', top: '0%', width: '50%', height: '100%' });
    expect(frame('two')).toEqual({ left: '50%', top: '0%', width: '50%', height: '100%' });
    expect(keyboard()).toEqual(['s-two']);
    expect(screen.queryByTestId('stage-drop')).toBeNull();
  });

  it('names the place a drop would take, and replaces from the centre', () => {
    show();
    dragOnto(tile('two'), dropZone('one'), 50, 5, false);
    expect(dropZone('one')().textContent).toBe('Split above');
    dragOnto(tile('two'), dropZone('one'), 50, 30);
    expect(terminals()).toEqual(['s-two']);
  });

  it('starts each drag with nothing marked', () => {
    show();
    dragOnto(tile('two'), dropZone('one'), 90, 30);
    fireEvent.dragStart(tile('three'), { dataTransfer: { setData: vi.fn() } });
    expect(dropZone('one')().textContent).toBe('');
  });

  it('takes the drop surface away when the dragged agent closes', () => {
    const { update } = show();
    dragOnto(tile('two'), dropZone('one'), 50, 5, false);
    update(worktree(['one', 'three']));
    expect(screen.queryByTestId('stage-drop')).toBeNull();
  });

  it('ends a drag whose tile was redrawn before it could report the end', () => {
    const { update } = show();
    const source = tile('two');
    fireEvent.dragStart(source, { dataTransfer: { setData: vi.fn() } });
    update(row('a', { layout: panes(['s-one', 's-two', 'zsh']), agents: [agent('one'), agent('two', { completionID: 'c' })] }));
    expect(source.isConnected).toBe(false);
    fireEvent.mouseMove(document.body, { buttons: 1 });
    expect(screen.getByTestId('stage-drop')).toBeTruthy();
    fireEvent.mouseMove(document.body, { buttons: 0 });
    expect(screen.queryByTestId('stage-drop')).toBeNull();
  });

  it('keeps a terminal mounted when another pane joins it', () => {
    show();
    const [first] = screen.getAllByTestId('terminal');
    choose('two', 'Show beside the stage');
    choose('three', 'Show beside the stage');
    expect(screen.getAllByTestId('terminal')[0]).toBe(first);
    expect(terminals()).toEqual(['s-one', 's-two', 's-three']);
  });

  it('puts a chosen agent in the focused pane', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.mouseDown(screen.getAllByTestId('terminal')[0]);
    fireEvent.click(tile('three'));
    expect(terminals()).toEqual(['s-three', 's-two']);
    expect(screen.getByRole('status', { name: 'focus' }).textContent).toBe('s-three');
  });

  it('shows Chat in one pane and a terminal in the other', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.click(within(card('two')).getByRole('button', { name: 'Chat' }));
    expect(terminals()).toEqual(['s-one']);
    expect(within(stagePane('two')).getByText('chat two')).toBeTruthy();
  });
});

// @spec WEB-13.3: While one pane is on the stage, the web client shall show it without a header or tabs; while several are, it shall name each in a slim header that removes its pane from the stage without closing its agent. Agents that no pane shows shall be chosen from their cards. While a shell has a stage header, its menu shall offer to close the terminal. While a shell has focus, the worktree menu shall offer to close it and, if it is on stage, to move it to the terminal drawer.
describe('pane headers', () => {
  it('has none for a pane on its own', () => {
    show();
    expect(within(stagePane('one')).queryAllByRole('button')).toEqual([]);
    expect(screen.queryByRole('tab')).toBeNull();
    fireEvent.click(tile('two'));
    expect(terminals()).toEqual(['s-two']);
  });

  const actions = () => {
    fireEvent.click(screen.getByRole('button', { name: 'Actions for a' }));
    return screen.getAllByRole('menuitem').map((item) => item.textContent);
  };

  it('closes a shell on its own from the worktree menu', async () => {
    show(worktree([]));
    expect(actions()).toContain('Close terminal');
    expect(screen.queryByRole('menuitem', { name: 'Move to terminal drawer' })).toBeNull();
    fireEvent.click(screen.getByRole('menuitem', { name: 'Close terminal' }));
    await waitFor(() => expect(fetch).toHaveBeenCalled());
    expect(JSON.parse(String(vi.mocked(fetch).mock.calls[0][1]!.body))).toEqual({ type: 'close', target: 'zsh', confirmIfRunning: true });
  });

  it('dismisses an open worktree menu if its close command would target another shell', () => {
    const { update } = show(worktree([], { layout: panes(['bash', 'zsh']) }), 'bash');
    expect(actions()).toContain('Close terminal');
    update(worktree([]));
    expect(screen.queryByRole('menuitem', { name: 'Close terminal' })).toBeNull();
    expect(actions()).toContain('Close terminal');
  });

  it('closes a shell directly from its split header even when the agent has focus', async () => {
    show(worktree(['one']), 'zsh');
    fireEvent.click(screen.getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Show beside the stage' }));
    fireEvent.mouseDown(within(stagePane('one')).getByTestId('terminal'));
    fireEvent.click(within(stagePane('zsh')).getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Close terminal' }));
    await waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
    expect(JSON.parse(String(vi.mocked(fetch).mock.calls[0][1]!.body))).toEqual({ type: 'close', target: 'zsh', confirmIfRunning: true });
  });

  it('takes a shell that stands in for the agents back to the drawer', () => {
    show(undefined, 'zsh');
    fireEvent.click(screen.getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Show beside the stage' }));
    fireEvent.click(within(stagePane('one')).getByRole('button', { name: 'Remove one from stage' }));
    expect(terminals()).toEqual(['zsh']);
    actions();
    fireEvent.click(screen.getByRole('menuitem', { name: 'Move to terminal drawer' }));
    expect(terminals()).toContain('s-one');
  });

  it('leaves the worktree menu alone while an agent is on stage', () => {
    show();
    expect(actions()).not.toContain('Close terminal');
  });

  it('also offers Close terminal in the worktree menu for a focused split shell', () => {
    show(worktree(['one']), 'zsh');
    fireEvent.click(screen.getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Show beside the stage' }));
    expect(actions()).toContain('Close terminal');
  });

  it('names each pane of a split stage and takes one away', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.click(within(stagePane('two')).getByRole('button', { name: 'Remove two from stage' }));
    expect(terminals()).toEqual(['s-one']);
    expect(tile('two')).toBeTruthy();
    expect(fetch).not.toHaveBeenCalled();
  });
});

// @spec WEB-13.4: When a person drags a stage divider or presses an arrow key on it, the web client shall resize the panes on its two sides once the drag ends, leaving each at least a tenth of the split.
describe('stage divider', () => {
  const divider = () => screen.getByRole('separator', { name: 'Resize panes' });

  it('resizes when the drag ends and not before', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.pointerDown(divider(), { clientX: 500, button: 0 });
    fireEvent.pointerMove(divider(), { clientX: 700 });
    expect(frame('one').width).toBe('50%');
    fireEvent.pointerUp(divider(), { clientX: 700 });
    expect(frame('one').width).toBe('70%');
    fireEvent.pointerMove(divider(), { clientX: 100 });
    expect(frame('one').width).toBe('70%');
  });

  it('leaves the keyboard with the terminal when pressed', () => {
    show();
    choose('two', 'Show beside the stage');
    expect(fireEvent.mouseDown(divider())).toBe(false);
  });

  it('answers to the arrow keys and stops at a tenth', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.keyDown(divider(), { key: 'ArrowLeft' });
    expect(frame('one').width).toBe('45%');
    fireEvent.keyDown(divider(), { key: 'ArrowUp' });
    expect(frame('one').width).toBe('45%');
    fireEvent.keyDown(divider(), { key: 'End' });
    expect([divider().getAttribute('aria-valuenow'), frame('one').width]).toEqual(['90', '90%']);
  });
});

// @spec WEB-13.5: When a person drags the terminal drawer's edge or presses an arrow key on it, the web client shall resize the drawer from its shown height, between 120 pixels and 70 percent of the workspace.
describe('drawer', () => {
  const edge = () => screen.getByRole('separator', { name: 'Resize terminals' });
  const height = () => screen.getByRole('region', { name: 'Terminals' }).style.height;

  // @spec WEB-13.11: While the terminal drawer is open, the web client shall let the person hide it without stopping a shell and shall hide it automatically when its last terminal closes.
  it('hides locally, reopens on the same tab and collapses after the last shell closes', async () => {
    const { update } = show(worktree(['one'], { layout: panes(['s-one', 'bash', 'zsh']) }), 'zsh');
    const drawer = () => screen.queryByRole('region', { name: 'Terminals' });
    fireEvent.click(within(drawer()!).getByRole('button', { name: 'Hide terminal drawer' }));
    expect(drawer()).toBeNull();
    expect(keyboard()).toEqual(['s-one']);
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    expect(keyboard()).toEqual(['zsh']);
    expect(fetch).not.toHaveBeenCalled();
    update(worktree(['one']));
    expect(drawer()).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Close terminal' }));
    await waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
    expect(drawer()).toBeTruthy();
    update(worktree(['one'], { layout: leaf('s-one') }));
    expect(drawer()).toBeNull();
    expect(keyboard()).toEqual(['s-one']);
    expect(screen.getByRole('button', { name: 'Terminal', pressed: false })).toBeTruthy();
  });

  it.each(['before', 'after'])('stays hidden when dismissed %s the split reply and before the next poll', async (when) => {
    let reply!: (response: Response) => void;
    vi.mocked(fetch).mockReturnValueOnce(new Promise((resolve) => { reply = resolve; }));
    const { update } = show(row('a', { layout: leaf('s-one'), agents: [agent('one')] }));
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    const hide = () => fireEvent.click(screen.getByRole('button', { name: 'Hide terminal drawer' }));
    if (when === 'before') hide();
    await act(async () => reply(Response.json({ ok: true, createdSessionName: 'zsh' })));
    if (when === 'after') hide();
    update(worktree(['one']));
    expect(terminals()).toEqual(['s-one']);
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    expect(keyboard()).toEqual(['zsh']);
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it('keeps a pending close tied to its tab when another tab is clicked', async () => {
    let reply!: (response: Response) => void;
    vi.mocked(fetch).mockReturnValueOnce(new Promise((resolve) => { reply = resolve; }));
    show(worktree(['one'], { layout: panes(['s-one', 'bash', 'zsh']) }), 'zsh');
    const close = () => fireEvent.click(screen.getByRole('button', { name: 'Close terminal' }));
    close();
    fireEvent.click(screen.getByRole('tab', { name: 'bash' }));
    close();
    expect(fetch).toHaveBeenCalledTimes(1);
    reply(Response.json({ ok: false, code: 'running-process', message: 'vim is still running.' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Close pane' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(JSON.parse(String(vi.mocked(fetch).mock.calls[1][1]!.body))).toEqual({ type: 'close', target: 'zsh' });
  });

  it('resizes by drag and by key within its limits', () => {
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    expect(height()).toBe('240px');
    fireEvent.pointerDown(edge(), { clientY: 360, button: 0 });
    fireEvent.pointerUp(edge(), { clientY: 300 });
    expect(height()).toBe('300px');
    fireEvent.keyDown(edge(), { key: 'ArrowDown' });
    expect(height()).toBe('276px');
    fireEvent.pointerDown(edge(), { clientY: 300, button: 0 });
    fireEvent.pointerUp(edge(), { clientY: -900 });
    expect(height()).toBe('420px');
  });

  it('asks for a first terminal when opened empty', async () => {
    show(row('a', { layout: leaf('s-one'), agents: [agent('one')] }));
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    await waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
    expect(within(screen.getByRole('region', { name: 'Terminals' })).getAllByRole('button', { name: 'New terminal' }).length).toBeGreaterThan(0);
  });
});

// @spec WEB-13.6: The web client shall show the agents column beside every worktree until a person hides it with its button, shall let the person drag its edge between 180 and 600 pixels, shall keep both choices for every worktree in that browser, and shall let the person reorder cards without changing the stage.
describe('agents column', () => {
  const column = () => screen.queryByRole('complementary', { name: 'Agents' });

  it('hides and shows for every worktree', () => {
    show(worktree(['one']));
    expect(tile('one')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Agents' }));
    expect(column()).toBeNull();
    cleanup();
    show({ ...worktree(['one', 'two']), path: '/r/other' });
    expect(column()).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Agents' }));
    expect(tile('two')).toBeTruthy();
  });

  it('keeps the width it is dragged to, within its limits', () => {
    show();
    const edge = () => screen.getByRole('separator', { name: 'Resize agents' });
    fireEvent.pointerDown(edge(), { clientX: 700, button: 0 });
    fireEvent.pointerUp(edge(), { clientX: 600 });
    expect(column()!.style.flexBasis).toBe('320px');
    fireEvent.pointerDown(edge(), { clientX: 600, button: 0 });
    fireEvent.pointerUp(edge(), { clientX: 990 });
    cleanup();
    show();
    expect(column()!.style.flexBasis).toBe('180px');
  });

  const order = () => gallery().getAllByRole('button', { name: /^Arrange/ }).map((button) => button.getAttribute('aria-label'));
  it('reorders tiles by drag and by menu', () => {
    show();
    dragOnto(tile('three'), () => tile('one'), 50, 5);
    expect(order()).toEqual(['Arrange three', 'Arrange one', 'Arrange two']);
    choose('one', 'Move down');
    expect(order()).toEqual(['Arrange three', 'Arrange two', 'Arrange one']);
    expect(terminals()).toEqual(['s-one']);
  });

  it('marks every agent that is asking, not only the first', () => {
    const asks = (name: string, attentionText: string) => leaf(name, { attentionText, attentionSource: 'agentStop' });
    show(worktree(['one', 'two'], {
      layout: { kind: 'split', direction: 'horizontal', ratio: 0.5, left: asks('s-one', 'Allow ls?'), right: asks('s-two', 'Allow rm?') },
    }));
    expect(card('one').textContent).toContain('Allow ls?');
    expect(card('two').textContent).toContain('Allow rm?');
    expect(card('two').textContent).toContain('asking you');
    expect(gallery().getByText('2 waiting on you')).toBeTruthy();
  });

  it('puts a finished agent on stage while its pane is open', () => {
    show(row('a', { layout: panes(['s-one', 's-done']), agents: [agent('one'), agent('done', { completionID: 'c', result: 'Shipped' }), agent('gone', { completionID: 'd', sessionName: undefined })] }));
    fireEvent.click(gallery().getByRole('button', { name: /^done/ }));
    expect(terminals()).toEqual(['s-done']);
    expect(gallery().queryByRole('button', { name: /^gone/ })).toBeNull();
  });
});

// @spec WEB-13.7: The web client shall remember each worktree's arrangement in that browser, drop sessions that have closed from it, and keep it while the worktree is not running.
describe('memory', () => {
  it('restores the arrangement of each worktree', () => {
    show();
    choose('two', 'Show beside the stage');
    fireEvent.keyDown(screen.getByRole('separator', { name: 'Resize panes' }), { key: 'Home' });
    fireEvent.click(screen.getByRole('button', { name: 'Agents' }));
    cleanup();
    show({ ...worktree(['one', 'two', 'three']), path: '/r/other' });
    expect(terminals()).toEqual(['s-one']);
    cleanup();
    show();
    expect(terminals()).toEqual(['s-one', 's-two']);
    expect(frame('one').width).toBe('10%');
    expect(screen.queryByRole('complementary', { name: 'Agents' })).toBeNull();
  });

  it('closes the pane of a session that ended and keeps the rest', () => {
    const { update } = show();
    choose('two', 'Show beside the stage');
    update(worktree(['one', 'three']));
    expect(terminals()).toEqual(['s-one']);
    expect(frame('one').width).toBe('100%');
    expect(keyboard()).toEqual(['s-one']);
  });

  it('survives a stopped worktree and damaged storage', () => {
    const { update } = show();
    choose('two', 'Show beside the stage');
    update(worktree([], { state: 'closed', layout: null, agents: [] }));
    update(worktree(['one', 'two', 'three']));
    expect(terminals()).toEqual(['s-one', 's-two']);
    cleanup();
    localStorage.setItem('graftty.workspace./r/a', '{"layout":{"version":1,"groups":[{}]}}');
    show();
    expect(terminals()).toEqual(['s-one']);
  });

  it('is not changed on screen by another window', () => {
    show();
    choose('two', 'Show beside the stage');
    const split = localStorage.getItem('graftty.workspace./r/a')!;
    choose('two', 'Remove from stage');
    cleanup();
    const { update } = show();
    localStorage.setItem('graftty.workspace./r/a', split);
    update(worktree(['one', 'two', 'three'], { displayName: 'renamed' }));
    expect(terminals()).toEqual(['s-one']);
  });

  it('shows a session chosen elsewhere once it appears', () => {
    const { update } = show(worktree(['one']), 's-new');
    expect(terminals()).toEqual(['s-one']);
    update(worktree(['one', 'new']));
    expect(terminals()).toEqual(['s-new']);
  });
});

// @spec WEB-13.8: The web client shall offer a menu command or a key for every arrangement that dragging can make.
describe('without dragging', () => {
  const move = (pane: string, place: string) => {
    fireEvent.change(screen.getByRole('combobox', { name: 'Pane' }), { target: { value: within(screen.getByRole('combobox', { name: 'Pane' })).getByRole<HTMLOptionElement>('option', { name: pane }).value } });
    fireEvent.change(screen.getByRole('combobox', { name: 'Place' }), { target: { value: place } });
    fireEvent.click(screen.getByRole('button', { name: 'Move' }));
  };

  it('moves an agent to any side of any pane, or into it', () => {
    show();
    choose('two', 'Show beside the stage');
    choose('three', 'Move to…');
    move('one', 'top');
    expect(frame('three')).toEqual({ left: '0%', top: '0%', width: '50%', height: '50%' });
    expect(frame('one')).toEqual({ left: '0%', top: '50%', width: '50%', height: '50%' });
    choose('three', 'Move to…');
    move('two', 'inside');
    expect(terminals()).toEqual(['s-one', 's-three']);
  });

  it('keeps its dialog out of the tile, which a drag would move', () => {
    show();
    choose('two', 'Move to…');
    expect(screen.getByRole('dialog', { name: 'Move two' }).closest('[draggable]')).toBeNull();
  });

  it('closes its dialog with the agent it would move, or the last pane it could move to', () => {
    const { update } = show();
    fireEvent.click(gallery().getByRole('button', { name: 'Arrange one' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Move to…' }));
    update(worktree(['two', 'three']));
    expect(screen.queryByRole('dialog')).toBeNull();
    cleanup();
    localStorage.clear();
    const shell = show(worktree(['one']));
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    for (const item of ['Show beside the stage', 'Move to…']) {
      fireEvent.click(screen.getByRole('button', { name: 'Arrange zsh' }));
      fireEvent.click(screen.getByRole('menuitem', { name: item }));
    }
    expect(screen.getByRole('dialog', { name: 'Move zsh' })).toBeTruthy();
    shell.update(worktree([], { layout: leaf('zsh') }));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(terminals()).toEqual(['zsh']);
  });

  it('puts a drawer shell on the stage and takes it back', () => {
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Terminal', pressed: false }));
    fireEvent.click(screen.getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Show beside the stage' }));
    expect(terminals()).toEqual(['s-one', 'zsh']);
    expect(within(screen.getByRole('region', { name: 'Terminals' })).queryByRole('tab')).toBeNull();
    fireEvent.click(within(stagePane('zsh')).getByRole('button', { name: 'Arrange zsh' }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Move to terminal drawer' }));
    expect(within(screen.getByRole('region', { name: 'Terminals' })).getByRole('tab', { name: 'zsh' })).toBeTruthy();
  });
});

// @spec WEB-13.9: When a person removes a pane from a split stage in the web client, the application shall keep its agents running behind a neighbouring pane and return its shell to the terminal drawer.
it('removes a pane without closing its agent', () => {
  show();
  choose('two', 'Show beside the stage');
  choose('two', 'Remove from stage');
  expect(terminals()).toEqual(['s-one']);
  expect(tile('two')).toBeTruthy();
  expect(fetch).not.toHaveBeenCalled();
  fireEvent.click(gallery().getByRole('button', { name: 'Arrange one' }));
  expect(screen.queryByRole('menuitem', { name: 'Remove from stage' })).toBeNull();
});

// @spec WEB-13.10: While the browser is at phone width, the web client shall show one agent at a time and shall leave the arrangement saved for wider windows unchanged.
it('shows one agent on a phone whatever the saved arrangement', () => {
  show();
  choose('two', 'Show beside the stage');
  cleanup();
  rows = [worktree(['one', 'two', 'three'])];
  render(<SessionPage />);
  expect(terminals()).toEqual(['s-two']);
  fireEvent.click(screen.getByRole('button', { name: 'Chat' }));
  expect(screen.getByText('chat two')).toBeTruthy();
  cleanup();
  show();
  expect(terminals()).toEqual(['s-one']);
  expect(within(stagePane('two')).getByText('chat two')).toBeTruthy();
});
