import { paneLeaves, type WorktreePanes } from '../paneTypes';
import { isCompleted } from './status';

/**
 * How this browser arranges a worktree: agents in stage panes and tabs, shells
 * in a drawer. A copy of Swift's `WorkspaceLayout`, held to the same rules by
 * `workspace-layout-rules.json`. Sessions are only referenced here, so no
 * change to a layout starts or stops anything.
 *
 * Functions that take a `draft` change it in place; call them inside `edit`.
 */
export interface WorkspaceLayout {
  version: 1;
  root: StageNode | null;
  groups: StageGroup[];
  terminals: string[];
  selectedTerminal: string | null;
  lastAgent: string | null;
  focusedSession: string | null;
  drawerVisible: boolean;
  drawerHeight: number;
  /** The person's tile order; absent until a second agent or a move sets it. */
  galleryOrder?: string[];
  /** The person's choice to show or hide the gallery; absent follows the agent count. */
  galleryVisible?: boolean;
}
/** One stage pane. Its sessions are tabs, of which it shows the selected one. */
export interface StageGroup { id: string; sessions: string[]; selected: string }
export type StageNode =
  | { kind: 'group'; id: string }
  | { kind: 'split'; vertical: boolean; ratio: number; first: StageNode; second: StageNode };
export type Edge = 'left' | 'right' | 'top' | 'bottom';
export type SplitPath = ('first' | 'second')[];
export interface Rect { x: number; y: number; width: number; height: number }

export const emptyLayout = (): WorkspaceLayout => ({
  version: 1, root: null, groups: [], terminals: [], selectedTerminal: null, lastAgent: null, focusedSession: null,
  drawerVisible: false, drawerHeight: 240,
});

/** Applies changes to a copy, or returns `layout` itself when they change nothing. */
export function edit(layout: WorkspaceLayout, change: (draft: WorkspaceLayout) => void): WorkspaceLayout {
  const draft = structuredClone(layout);
  change(draft);
  return JSON.stringify(draft) === JSON.stringify(layout) ? layout : draft;
}

// ── Reading ─────────────────────────────────────────────────────────

const groupIDs = (node: StageNode | null): string[] =>
  (!node ? [] : node.kind === 'group' ? [node.id] : [...groupIDs(node.first), ...groupIDs(node.second)]);
const sessionsOf = (layout: WorkspaceLayout) => [...layout.groups.flatMap((group) => group.sessions), ...layout.terminals];
const groupWithID = (layout: WorkspaceLayout, id: string) => layout.groups.find((group) => group.id === id);

export const groupOf = (layout: WorkspaceLayout, session: string | null) =>
  layout.groups.find((group) => session !== null && group.sessions.includes(session));
/** The stage panes from first to last, as a reader meets them. */
export const stagePanes = (layout: WorkspaceLayout): StageGroup[] => groupIDs(layout.root).flatMap((id) => groupWithID(layout, id) ?? []);
export const isOnStage = (layout: WorkspaceLayout, session: string) => groupOf(layout, session)?.selected === session;

/** Every session with a place on or behind the stage, in tile order. */
export function gallerySessions(layout: WorkspaceLayout): string[] {
  const placed = stagePanes(layout).flatMap((group) => group.sessions);
  const ordered = (layout.galleryOrder ?? []).filter((session) => placed.includes(session));
  return [...ordered, ...placed.filter((session) => !ordered.includes(session))];
}

/** The stage pane a newly staged agent replaces. */
export const focusedGroup = (layout: WorkspaceLayout) =>
  groupOf(layout, layout.focusedSession) ?? groupOf(layout, layout.lastAgent) ?? stagePanes(layout)[0];
/** The session that takes the keyboard. */
export const focusTarget = (layout: WorkspaceLayout) =>
  layout.focusedSession ?? layout.lastAgent ?? (layout.drawerVisible ? layout.selectedTerminal : null);
export const showsGallery = (layout: WorkspaceLayout, agentCount: number) => layout.galleryVisible ?? agentCount >= 2;

/** Where a drop on a stage pane lands: its side thirds split left or right, the
 *  top or bottom of the middle splits above or below, and the centre replaces. */
export function dropEdge(x: number, y: number, width: number, height: number): Edge | null {
  if (x < width * 0.3) return 'left';
  if (x > width * 0.7) return 'right';
  if (y < height * 0.3) return 'top';
  if (y > height * 0.7) return 'bottom';
  return null;
}

export const MIN_DRAWER_HEIGHT = 120;
export const maxDrawerHeight = (available: number) => Math.max(0, available * 0.7);
export function clampedDrawerHeight(requested: number, available: number): number {
  const maximum = maxDrawerHeight(available);
  return Math.min(Math.max(Math.min(MIN_DRAWER_HEIGHT, maximum), requested), maximum);
}
export const resizedDrawerHeight = (requested: number, by: number, available: number) =>
  clampedDrawerHeight(clampedDrawerHeight(requested, available) + by, available);

export interface StageDivider extends Rect { path: SplitPath; vertical: boolean; ratio: number }
/** Panes and dividers in fractions of the stage. A divider carries the split it
 *  divides. A flat list keeps a pane's terminal mounted when others split. */
export function stageGeometry(layout: WorkspaceLayout) {
  const panes: (Rect & { group: StageGroup })[] = [];
  const dividers: StageDivider[] = [];
  const place = (node: StageNode, rect: Rect, path: SplitPath) => {
    if (node.kind === 'group') {
      const group = groupWithID(layout, node.id);
      if (group) panes.push({ group, ...rect });
      return;
    }
    const { vertical, ratio } = node;
    dividers.push({ path, vertical, ratio, ...rect });
    place(node.first, vertical ? { ...rect, height: rect.height * ratio } : { ...rect, width: rect.width * ratio }, [...path, 'first']);
    place(node.second, vertical
      ? { ...rect, y: rect.y + rect.height * ratio, height: rect.height * (1 - ratio) }
      : { ...rect, x: rect.x + rect.width * ratio, width: rect.width * (1 - ratio) }, [...path, 'second']);
  };
  if (layout.root) place(layout.root, { x: 0, y: 0, width: 1, height: 1 }, []);
  return { panes, dividers };
}

// ── Changing ────────────────────────────────────────────────────────

const without = (sessions: string[], session: string) => sessions.filter((other) => other !== session);

function replaceNode(node: StageNode | null, id: string, replacement: StageNode | null): StageNode | null {
  if (!node) return null;
  if (node.kind === 'group') return node.id === id ? replacement : node;
  const first = replaceNode(node.first, id, replacement);
  const second = replaceNode(node.second, id, replacement);
  return first && second ? { ...node, first, second } : first ?? second;
}

function addGroup(draft: WorkspaceLayout, session: string): StageGroup {
  let number = 1;
  while (groupWithID(draft, `pane-${number}`)) number += 1;
  const group = { id: `pane-${number}`, sessions: [session], selected: session };
  draft.groups.push(group);
  return group;
}

export function toggleGallery(draft: WorkspaceLayout, agentCount: number): void {
  draft.galleryVisible = !showsGallery(draft, agentCount);
}

const MIN_RATIO = 0.1;
const MAX_RATIO = 0.9;
export function setRatio(draft: WorkspaceLayout, path: SplitPath, ratio: number): void {
  let node = draft.root;
  for (const side of path) node = node?.kind === 'split' ? node[side] : null;
  if (node?.kind === 'split') node.ratio = Math.min(MAX_RATIO, Math.max(MIN_RATIO, ratio));
}

export function select(draft: WorkspaceLayout, session: string): void {
  if (!sessionsOf(draft).includes(session)) return;
  draft.focusedSession = session;
  const group = groupOf(draft, session);
  if (group) {
    group.selected = session;
    draft.lastAgent = session;
  } else {
    draft.selectedTerminal = session;
    draft.drawerVisible = true;
  }
}

/** Puts an agent on stage in the focused pane, or focuses the pane that already
 *  shows it, so that no terminal is shown twice. */
export function stage(draft: WorkspaceLayout, session: string): void {
  if (!groupOf(draft, session)) return;
  if (!isOnStage(draft, session)) move(draft, session, focusedGroup(draft)!.id);
  select(draft, session);
}

/** Takes a pane off a split stage, keeping its agents behind a neighbour. The last pane stays. */
export function removePane(draft: WorkspaceLayout, id: string): void {
  const order = groupIDs(draft.root);
  const position = order.indexOf(id);
  const removed = groupWithID(draft, id);
  const neighbour = groupWithID(draft, order[position > 0 ? position - 1 : 1]);
  if (!removed || position < 0 || !neighbour) return;
  neighbour.sessions.push(...removed.sessions);
  draft.groups = draft.groups.filter((group) => group !== removed);
  draft.root = replaceNode(draft.root, id, null);
  if (draft.focusedSession && removed.sessions.includes(draft.focusedSession)) draft.focusedSession = neighbour.selected;
  if (draft.lastAgent && removed.sessions.includes(draft.lastAgent)) draft.lastAgent = neighbour.selected;
}

/** A shell has no tile, so one a stage change leaves hidden behind a pane goes back to the drawer. */
export function returnHiddenShellsToDrawer(draft: WorkspaceLayout, isAgent: (session: string) => boolean): void {
  const hidden = draft.groups.flatMap((group) => group.sessions.filter((session) => session !== group.selected && !isAgent(session)));
  for (const shell of hidden) moveToDrawer(draft, shell);
}

export function moveTile(draft: WorkspaceLayout, session: string, target: string, after: boolean): void {
  const order = gallerySessions(draft);
  if (session === target || !order.includes(session) || !order.includes(target)) return;
  draft.galleryOrder = insertBeside(order, session, target, after);
}

function insertBeside(sessions: string[], session: string, target: string, after: boolean): string[] {
  const rest = without(sessions, session);
  return rest.toSpliced(rest.indexOf(target) + (after ? 1 : 0), 0, session);
}

/** A new agent joins the last agent's pane, never a shell's, so it hides no shell. */
export function addAgent(draft: WorkspaceLayout, session: string, isAgent: (session: string) => boolean = () => true): void {
  if (sessionsOf(draft).includes(session)) { select(draft, session); return; }
  draft.galleryOrder = [...gallerySessions(draft), session];
  // A second agent opens the gallery by itself, whatever was chosen while there was only one.
  if (draft.groups.flatMap((group) => group.sessions).filter(isAgent).length === 1) delete draft.galleryVisible;
  const group = (draft.lastAgent && isAgent(draft.lastAgent) ? groupOf(draft, draft.lastAgent) : undefined)
    ?? draft.groups.find(({ selected }) => isAgent(selected)) ?? draft.groups[0];
  if (group) {
    group.sessions.push(session);
    group.selected = session;
  } else {
    draft.root = { kind: 'group', id: addGroup(draft, session).id };
  }
  draft.lastAgent = session;
  // With only shells on stage, the agent takes one's place.
  returnHiddenShellsToDrawer(draft, isAgent);
}

export function addTerminal(draft: WorkspaceLayout, session: string): void {
  if (sessionsOf(draft).includes(session)) { select(draft, session); return; }
  draft.terminals.push(session);
  draft.selectedTerminal = session;
  draft.drawerVisible = true;
}

export function openDrawer(draft: WorkspaceLayout): void { draft.drawerVisible = true; }
export function hideDrawer(draft: WorkspaceLayout): void {
  draft.drawerVisible = false;
  if (draft.lastAgent) select(draft, draft.lastAgent);
}

export function remove(draft: WorkspaceLayout, session: string): void {
  if (draft.galleryOrder) draft.galleryOrder = without(draft.galleryOrder, session);
  if (draft.galleryOrder?.length === 0) delete draft.galleryOrder;
  detach(draft, session);
}

/** Takes a session out of its pane or the drawer, keeping its tile position for a move. */
function detach(draft: WorkspaceLayout, session: string): void {
  draft.terminals = without(draft.terminals, session);
  if (draft.selectedTerminal === session) draft.selectedTerminal = draft.terminals[0] ?? null;
  for (const group of draft.groups) {
    group.sessions = without(group.sessions, session);
    if (group.sessions.length === 0) draft.root = replaceNode(draft.root, group.id, null);
    else if (group.selected === session) group.selected = group.sessions[0];
  }
  draft.groups = draft.groups.filter((group) => group.sessions.length > 0);
  if (draft.lastAgent === session) draft.lastAgent = draft.groups[0]?.selected ?? null;
  if (draft.focusedSession === session) draft.focusedSession = draft.lastAgent ?? draft.selectedTerminal;
}

export function move(draft: WorkspaceLayout, session: string, target: string): void {
  if (!sessionsOf(draft).includes(session) || !groupWithID(draft, target)) return;
  if (groupOf(draft, session)?.id === target) { select(draft, session); return; }
  detach(draft, session);
  const group = groupWithID(draft, target)!;
  group.sessions.push(session);
  group.selected = session;
  draft.lastAgent = session;
}

/** Reordering inside a pane selects nothing; a tab from elsewhere is shown where it lands. */
export function moveTab(draft: WorkspaceLayout, session: string, target: string, after: boolean): void {
  const destination = groupOf(draft, target);
  if (session === target || !destination || !sessionsOf(draft).includes(session)) return;
  if (groupOf(draft, session) !== destination) move(draft, session, destination.id);
  destination.sessions = insertBeside(destination.sessions, session, target, after);
}

export function moveToDrawer(draft: WorkspaceLayout, session: string): void {
  if (!sessionsOf(draft).includes(session)) return;
  remove(draft, session);
  addTerminal(draft, session);
}

export function split(draft: WorkspaceLayout, session: string, target: string, edge: Edge): void {
  const destination = groupWithID(draft, target);
  if (!destination || !sessionsOf(draft).includes(session)) return;
  if (destination.sessions.length === 1 && destination.selected === session) return;
  detach(draft, session);
  const added: StageNode = { kind: 'group', id: addGroup(draft, session).id };
  const existing: StageNode = { kind: 'group', id: target };
  const before = edge === 'left' || edge === 'top';
  draft.root = replaceNode(draft.root, target, {
    kind: 'split', vertical: edge === 'top' || edge === 'bottom', ratio: 0.5,
    first: before ? added : existing, second: before ? existing : added,
  });
  draft.lastAgent = session;
}

/** Shows a session at an edge of a pane, or in the pane itself, and focuses it. */
export function place(draft: WorkspaceLayout, session: string, pane: string, edge: Edge | null): void {
  if (edge) split(draft, session, pane, edge);
  else move(draft, session, pane);
  select(draft, session);
}

// ── Following the host ──────────────────────────────────────────────

/**
 * Drops closed sessions and places new ones, leaving what is shown and focused
 * alone. `launched` names agents the host started: such a pane can arrive
 * before its agent is bound to it, so it first lands in the drawer.
 *
 * Swift also tracks agents that outlive their pane. The web client lists those
 * under Finished instead, so they never reach a layout.
 */
export function reconcile(draft: WorkspaceLayout, host: { live: string[]; agents: Set<string>; launched: Set<string> }): void {
  const previous = structuredClone(draft);
  const isAgent = (session: string) => host.agents.has(session) || host.launched.has(session);
  for (const session of sessionsOf(draft)) if (!host.live.includes(session)) remove(draft, session);
  for (const session of host.live) {
    if (sessionsOf(draft).includes(session)) continue;
    if (host.agents.has(session)) addAgent(draft, session, isAgent);
    else addTerminal(draft, session);
  }
  const misfiled = draft.terminals.filter((session) => host.launched.has(session));
  for (const session of misfiled) {
    remove(draft, session);
    addAgent(draft, session, isAgent);
  }
  for (const group of previous.groups) select(draft, group.selected);
  if (previous.lastAgent) select(draft, previous.lastAgent);
  // A drawer terminal moved into the tabs above must not become its pane's visible tab.
  if (previous.selectedTerminal && draft.terminals.includes(previous.selectedTerminal)) select(draft, previous.selectedTerminal);
  const focused = previous.focusedSession;
  draft.focusedSession = focused && sessionsOf(draft).includes(focused) ? focused : null;
  draft.drawerVisible = previous.drawerVisible;
  if (focused && misfiled.includes(focused)) select(draft, focused);
  if (misfiled.length > 0 && draft.terminals.length === 0) draft.drawerVisible = false;
}

const agentSessions = (worktree: WorktreePanes) => new Set((worktree.agents ?? []).flatMap((agent) => agent.sessionName ?? []));

/** Changes a layout as the person asked, then puts any shell that hid back in the drawer. */
export function rearrange(layout: WorkspaceLayout, worktree: WorktreePanes, change: (draft: WorkspaceLayout) => void): WorkspaceLayout {
  const agents = agentSessions(worktree);
  return edit(layout, (draft) => {
    change(draft);
    returnHiddenShellsToDrawer(draft, (session) => agents.has(session));
    // A shell that joins the open drawer must not cover the one being typed in.
    const focused = draft.focusedSession;
    if (focused && draft.drawerVisible && draft.terminals.includes(focused)) select(draft, focused);
  });
}

/** With nothing on stage the workspace shows the host's split, which has no agent
 *  controls, so an agent started by hand in a shell then takes the empty stage. */
function fillEmptyStage(draft: WorkspaceLayout, isAgent: (session: string) => boolean): void {
  const started = draft.terminals.filter(isAgent);
  if (draft.root || started.length === 0) return;
  const { focusedSession } = draft;
  for (const session of started) {
    remove(draft, session);
    addAgent(draft, session, isAgent);
  }
  select(draft, focusedSession ?? started[0]);
  if (draft.terminals.length === 0) draft.drawerVisible = false;
}

/** An agent can exit to its shell behind another tab. That shell joins the drawer
 *  without opening it or replacing the terminal it shows. */
function fileHiddenShells(draft: WorkspaceLayout, isAgent: (session: string) => boolean): void {
  if (!draft.root) return;
  const { drawerVisible, selectedTerminal } = draft;
  returnHiddenShellsToDrawer(draft, isAgent);
  draft.drawerVisible = drawerVisible;
  draft.selectedTerminal = selectedTerminal ?? draft.selectedTerminal;
  // A new agent can take the place of the shell that had the keyboard.
  const shown = draft.drawerVisible ? draft.selectedTerminal : null;
  if (draft.focusedSession !== shown && draft.focusedSession && draft.terminals.includes(draft.focusedSession)) draft.focusedSession = null;
}

/** The saved layout brought up to date with the host, showing `focus` when it is given and open. */
export function arrange(saved: WorkspaceLayout | undefined, worktree: WorktreePanes, focus: string | null): WorkspaceLayout {
  const agents = worktree.agents ?? [];
  const live = paneLeaves(worktree.layout).map((leaf) => leaf.sessionName);
  const bound = agentSessions(worktree);
  const isAgent = (session: string) => bound.has(session);
  return rearrange(saved ?? emptyLayout(), worktree, (draft) => {
    reconcile(draft, {
      live, agents: bound,
      launched: new Set(agents.flatMap((agent) => (agent.launched && agent.sessionName ? [agent.sessionName] : []))),
    });
    fillEmptyStage(draft, isAgent);
    fileHiddenShells(draft, isAgent);
    // Collapse only on the transition to empty. Opening the drawer can start a new shell asynchronously.
    if (draft.root && saved?.terminals.length && draft.terminals.length === 0) draft.drawerVisible = false;
    if (!saved) {
      const open = agents.filter((agent) => agent.sessionName && live.includes(agent.sessionName));
      const unfinished = open.filter((agent) => !isCompleted(agent));
      const lead = unfinished.find((agent) => agent.isPrimary) ?? unfinished[0] ?? open[0];
      if (lead) select(draft, lead.sessionName!);
      draft.selectedTerminal = draft.terminals[0] ?? null;
      draft.drawerVisible = !lead;
    }
    if (focus) select(draft, focus);
  });
}

export const holds = (layout: WorkspaceLayout, session: string) => sessionsOf(layout).includes(session);

// ── Storage ─────────────────────────────────────────────────────────

const isStrings = (value: unknown): value is string[] => Array.isArray(value) && value.every((item) => typeof item === 'string');

function isNode(value: unknown): value is StageNode {
  const node = value as StageNode | null;
  if (node?.kind === 'group') return typeof node.id === 'string';
  return node?.kind === 'split' && typeof node.vertical === 'boolean' && Number.isFinite(node.ratio) && isNode(node.first) && isNode(node.second);
}

/** A stored layout, or undefined when it is missing, damaged or from another version. */
export function parseLayout(value: unknown): WorkspaceLayout | undefined {
  const saved = value as WorkspaceLayout | null | undefined;
  if (saved?.version !== 1 || !Array.isArray(saved.groups) || !isStrings(saved.terminals)) return undefined;
  if (saved.root !== null && !isNode(saved.root)) return undefined;
  if (!saved.groups.every((group) => isStrings(group?.sessions) && group.sessions.includes(group.selected))) return undefined;
  if (saved.galleryOrder !== undefined && !isStrings(saved.galleryOrder)) return undefined;
  const sessions = sessionsOf(saved);
  if (new Set(sessions).size !== sessions.length) return undefined;
  // Every pane needs its group and every group its pane.
  if (groupIDs(saved.root).sort().join() !== saved.groups.map((group) => group.id).sort().join()) return undefined;
  const known = (session: string | null) => (session !== null && sessions.includes(session) ? session : null);
  return {
    ...saved,
    selectedTerminal: saved.terminals.includes(saved.selectedTerminal ?? '') ? saved.selectedTerminal : saved.terminals[0] ?? null,
    lastAgent: groupOf(saved, saved.lastAgent) ? saved.lastAgent : saved.groups[0]?.selected ?? null,
    focusedSession: known(saved.focusedSession),
    drawerVisible: saved.drawerVisible === true,
    drawerHeight: Number.isFinite(saved.drawerHeight) ? saved.drawerHeight : 240,
  };
}
