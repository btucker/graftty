import { describe, expect, it } from 'vitest';
import rules from '../../../Tests/GrafttyProtocolTests/Fixtures/workspace-layout-rules.json';
import { agent, leaf, row } from '../testRows';
import {
  addAgent, addTerminal, arrange, dropEdge, edit, emptyLayout, focusTarget, gallerySessions, groupOf, hideDrawer, move, moveTab, moveTile,
  moveToDrawer, openDrawer, parseLayout, rearrange, reconcile, remove, removePane, resizedDrawerHeight, returnHiddenShellsToDrawer, select, setRatio, split,
  stage, stageGeometry, toggleGallery, type Edge, type StageNode, type WorkspaceLayout,
} from './workspaceLayout';

interface Step {
  op: string; session?: string; pane?: string; target?: string; edge?: string; after?: boolean; count?: number;
  live?: string[]; agents?: string[]; launched?: string[];
}

function apply(layout: WorkspaceLayout, step: Step): void {
  const { session = '', target = '', after = false } = step;
  const pane = (step.pane && groupOf(layout, step.pane)?.id) || 'absent';
  const agents = new Set(step.agents);
  const operations: Record<string, () => unknown> = {
    addAgent: () => addAgent(layout, session),
    addTerminal: () => addTerminal(layout, session),
    select: () => select(layout, session),
    stage: () => stage(layout, session),
    split: () => split(layout, session, pane, step.edge as Edge),
    move: () => move(layout, session, pane),
    moveTab: () => moveTab(layout, session, target, after),
    moveTile: () => moveTile(layout, session, target, after),
    moveToDrawer: () => moveToDrawer(layout, session),
    removePane: () => removePane(layout, pane),
    remove: () => remove(layout, session),
    openDrawer: () => openDrawer(layout),
    hideDrawer: () => hideDrawer(layout),
    toggleGallery: () => toggleGallery(layout, step.count!),
    returnHiddenShells: () => returnHiddenShellsToDrawer(layout, (name) => agents.has(name)),
    reconcile: () => reconcile(layout, { live: step.live!, agents, launched: new Set(step.launched) }),
  };
  operations[step.op]();
}

function resultOf(layout: WorkspaceLayout) {
  const describeNode = (node: StageNode): object => {
    if (node.kind === 'split') return { vertical: node.vertical, ratio: node.ratio, first: describeNode(node.first), second: describeNode(node.second) };
    const group = layout.groups.find(({ id }) => id === node.id)!;
    return { tabs: group.sessions, selected: group.selected };
  };
  const present = <T,>(key: string, value: T | null | undefined) => (value === null || value === undefined ? {} : { [key]: value });
  return {
    ...present('stage', layout.root && describeNode(layout.root)), terminals: layout.terminals, gallery: gallerySessions(layout),
    ...present('galleryVisible', layout.galleryVisible), drawerVisible: layout.drawerVisible,
    ...present('selectedTerminal', layout.selectedTerminal), ...present('lastAgent', layout.lastAgent), ...present('focused', layout.focusedSession),
  };
}

// @spec WEB-13.1: While arranging a worktree's agents and shells, the web client shall follow the same stage, tab, gallery and drawer rules as the Mac workspace, keeping every session in exactly one position.
describe('the Mac layout rules', () => {
  // WorkspaceLayoutWebRulesTests replays the same file against the Swift type.
  it.each(rules.cases)('$name', ({ steps, result }) => {
    const layout = emptyLayout();
    for (const step of steps as Step[]) {
      apply(layout, step);
      const placed = [...layout.groups.flatMap((group) => group.sessions), ...layout.terminals];
      expect(new Set(placed).size).toBe(placed.length);
    }
    expect(resultOf(layout)).toEqual(result);
  });

  it('chooses the same drop edge and drawer height', () => {
    for (const drop of rules.drops) expect(dropEdge(drop.x, drop.y, drop.width, drop.height)).toBe('edge' in drop ? drop.edge : null);
    for (const { requested, by, available, height } of rules.drawerHeights) expect(resizedDrawerHeight(requested, by, available)).toBe(height);
  });
});

const sideBySide = () => edit(emptyLayout(), (draft) => {
  for (const name of ['a', 'b', 'c']) addAgent(draft, name);
  split(draft, 'b', groupOf(draft, 'a')!.id, 'right');
  split(draft, 'c', groupOf(draft, 'b')!.id, 'bottom');
});

describe('stage geometry', () => {
  it('places each pane and divider from the nested ratios', () => {
    const layout = edit(sideBySide(), (draft) => { setRatio(draft, [], 0.25); setRatio(draft, ['second'], 0.6); });
    const { panes, dividers } = stageGeometry(layout);
    expect(panes.map(({ group, ...rect }) => [group.selected, rect])).toEqual([
      ['a', { x: 0, y: 0, width: 0.25, height: 1 }],
      ['b', { x: 0.25, y: 0, width: 0.75, height: 0.6 }],
      ['c', { x: 0.25, y: 0.6, width: 0.75, height: 0.4 }],
    ]);
    expect(dividers).toEqual([
      { path: [], vertical: false, ratio: 0.25, x: 0, y: 0, width: 1, height: 1 },
      { path: ['second'], vertical: true, ratio: 0.6, x: 0.25, y: 0, width: 0.75, height: 1 },
    ]);
  });

  it('keeps a tenth of the split for each side and ignores a path that is gone', () => {
    const layout = edit(sideBySide(), (draft) => { setRatio(draft, [], 0.01); setRatio(draft, ['first'], 0.7); });
    expect(stageGeometry(layout).dividers.map(({ ratio }) => ratio)).toEqual([0.1, 0.5]);
  });
});

it('returns the same layout when an edit changes nothing', () => {
  const layout = sideBySide();
  expect(edit(layout, (draft) => stage(draft, 'absent'))).toBe(layout);
});

describe('a saved layout', () => {
  it('survives storage', () => {
    const layout = edit(sideBySide(), (draft) => { addTerminal(draft, 'zsh'); moveTile(draft, 'c', 'a', false); toggleGallery(draft, 3); });
    expect(parseLayout(JSON.parse(JSON.stringify(layout)))).toEqual(layout);
  });

  it.each<[string, (layout: WorkspaceLayout) => unknown]>([
    ['nothing', () => undefined],
    ['another version', (layout) => ({ ...layout, version: 2 })],
    ['a pane with no group', (layout) => ({ ...layout, groups: layout.groups.slice(1) })],
    ['a group with no pane', (layout) => ({ ...layout, root: null })],
    ['a session in two places', (layout) => ({ ...layout, terminals: ['a'] })],
    ['a selection outside its pane', (layout) => ({ ...layout, groups: layout.groups.map((group) => ({ ...group, selected: 'zzz' })) })],
    ['a ratio that is not a number', (layout) => ({ ...layout, root: { ...layout.root, ratio: null } })],
    ['a damaged tile order', (layout) => ({ ...layout, galleryOrder: 'a' })],
  ])('is ignored when it holds %s', (_, damage) => {
    expect(parseLayout(damage(sideBySide()))).toBeUndefined();
  });
});

describe('arrange', () => {
  const panes = (...names: string[]) => names.slice(1).reduce<ReturnType<typeof row>['layout']>(
    (left, name) => ({ kind: 'split', direction: 'horizontal', ratio: 0.5, left: left!, right: leaf(name) }), leaf(names[0]));
  const worktree = (sessions: string[], agents: ReturnType<typeof agent>[]) => row('w', { layout: panes(...sessions), agents });

  it('first shows the lead agent, with the others behind it and shells in a closed drawer', () => {
    const layout = arrange(undefined, worktree(['s-one', 's-two', 'zsh'], [agent('one'), agent('two', { isPrimary: true })]), null);
    expect(resultOf(layout)).toMatchObject({ stage: { tabs: ['s-one', 's-two'], selected: 's-two' }, terminals: ['zsh'], drawerVisible: false });
    expect(focusTarget(layout)).toBe('s-two');
  });

  it('keeps an agent whose turn is complete on the stage while its pane is open', () => {
    const layout = arrange(undefined, worktree(['s-one', 's-two'], [agent('one', { completionID: 'c' }), agent('two')]), null);
    expect(layout.terminals).toEqual([]);
    expect(gallerySessions(layout)).toEqual(['s-one', 's-two']);
  });

  it('shows a session asked for from outside and returns a shell it hides to the drawer', () => {
    const wt = worktree(['s-one', 's-two', 'zsh'], [agent('one'), agent('two')]);
    const shellBeside = edit(arrange(undefined, wt, null), (draft) => {
      split(draft, 'zsh', groupOf(draft, 's-one')!.id, 'right');
      move(draft, 's-two', groupOf(draft, 'zsh')!.id);
      select(draft, 'zsh');
    });
    const layout = arrange(shellBeside, wt, 's-two');
    expect(focusTarget(layout)).toBe('s-two');
    expect(layout.terminals).toEqual(['zsh']);
  });

  it('focuses a remaining agent when the focused pane closes', () => {
    const wt = worktree(['s-one', 's-two'], [agent('one'), agent('two')]);
    const layout = arrange(arrange(undefined, wt, 's-one'), worktree(['s-two'], [agent('two')]), 's-one');
    expect(focusTarget(layout)).toBe('s-two');
  });

  it('first shows a running agent rather than a finished lead', () => {
    const layout = arrange(undefined, worktree(['s-done', 's-run'], [agent('done', { completionID: 'c', isPrimary: true }), agent('run')]), null);
    expect(focusTarget(layout)).toBe('s-run');
  });

  it('puts an agent started by hand on an empty stage', () => {
    const shells = arrange(undefined, worktree(['zsh', 'bash'], []), 'bash');
    const layout = arrange(shells, worktree(['zsh', 'bash'], [agent('one', { sessionName: 'zsh', launched: false })]), null);
    expect(resultOf(layout)).toMatchObject({ stage: { tabs: ['zsh'], selected: 'zsh' }, terminals: ['bash'], focused: 'bash', drawerVisible: true });
  });

  it('files the shell of an agent that exited behind a tab without touching the drawer', () => {
    const before = worktree(['s-one', 's-two', 'zsh'], [agent('one'), agent('two')]);
    const after = worktree(['s-one', 's-two', 'zsh'], [agent('one')]);
    const closed = arrange(arrange(undefined, before, null), after, null);
    expect(resultOf(closed)).toMatchObject({ terminals: ['zsh', 's-two'], selectedTerminal: 'zsh', drawerVisible: false, focused: 's-one' });
    const typing = arrange(arrange(undefined, before, 'zsh'), after, null);
    expect(resultOf(typing)).toMatchObject({ terminals: ['zsh', 's-two'], selectedTerminal: 'zsh', drawerVisible: true, focused: 'zsh' });
  });

  it('gives the keyboard to a new agent that takes the place of a lone shell', () => {
    const exited = arrange(arrange(undefined, worktree(['s-one'], [agent('one')]), null), worktree(['s-one'], []), null);
    const layout = arrange(exited, worktree(['s-one', 's-two'], [agent('two', { launched: true })]), null);
    expect(resultOf(layout)).toMatchObject({ stage: { selected: 's-two' }, terminals: ['s-one'], drawerVisible: false });
    expect(focusTarget(layout)).toBe('s-two');
  });

  it('keeps the drawer on the shell being typed in when another shell leaves the stage', () => {
    const wt = worktree(['s-one', 'zsh', 'bash'], [agent('one')]);
    const beside = edit(arrange(undefined, wt, null), (draft) => { split(draft, 'bash', groupOf(draft, 's-one')!.id, 'right'); select(draft, 'zsh'); });
    const layout = rearrange(beside, wt, (draft) => removePane(draft, groupOf(draft, 'bash')!.id));
    expect(resultOf(layout)).toMatchObject({ terminals: ['zsh', 'bash'], selectedTerminal: 'zsh', focused: 'zsh' });
  });
});
