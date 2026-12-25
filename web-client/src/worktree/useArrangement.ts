import { useEffect, useMemo, useState, type DragEvent } from 'react';
import { displayTitle, paneLeaves, type AgentSession, type WorktreePanes } from '../paneTypes';
import { agentName } from './status';
import { useWorkspaceState } from './useWorkspaceState';
import { arrange, emptyLayout, focusTarget, holds, place, rearrange, select, type Edge, type WorkspaceLayout } from './workspaceLayout';

/** A worktree's arrangement in this browser and the ways to change it. */
export interface Arrangement {
  layout: WorkspaceLayout;
  /** The session that takes the keyboard. */
  focused: string | null;
  /** Applies one change. Combine steps in one call: a second call in the same event would undo the first. */
  change: (change: (draft: WorkspaceLayout) => void) => void;
  focus: (session: string) => void;
  /** Puts a session at an edge of a pane, or in it for null, and focuses it. */
  place: (session: string, pane: string, edge: Edge | null) => void;
  agentOf: (session: string) => AgentSession | undefined;
  titleOf: (session: string) => string;
  /** The session being dragged, while it is still open. */
  dragging: string | null;
  endDrag: () => void;
  dragSource: (session: string) => { draggable: true; onDragStart: (event: DragEvent) => void; onDragEnd: () => void };
}

export function useArrangement(worktree: WorktreePanes, focusedSession: string | null, onFocus: (session: string) => void) {
  const [view, setView] = useWorkspaceState(worktree.path);
  const [dragged, setDragged] = useState<string | null>(null);
  // The shell asks for a session by changing `focusedSession`. Each request is
  // shown once, when its pane exists, so it cannot undo a later choice here.
  const [answered, setAnswered] = useState<string | null>(null);
  const request = focusedSession === answered ? null : focusedSession;
  const running = worktree.state === 'running' && worktree.layout !== null;
  const { layout: saved } = view;
  // A stopped worktree has no panes; following it would forget the arrangement.
  const layout = useMemo(() => (running ? arrange(saved, worktree, request) : saved ?? emptyLayout()), [running, saved, worktree, request]);
  useEffect(() => {
    if (!running) return;
    if (layout !== saved) setView({ layout });
    if (request === null || holds(layout, request)) setAnswered(focusedSession);
  }, [running, layout, saved, setView, request, focusedSession]);

  // A source that is redrawn during its drag gets no `dragend`. Browsers send no
  // mouse moves during a drag, so one with no button held means the drag is over.
  useEffect(() => {
    if (dragged === null) return;
    const onMove = (event: MouseEvent) => { if (event.buttons === 0) setDragged(null); };
    window.addEventListener('mousemove', onMove, true);
    return () => window.removeEventListener('mousemove', onMove, true);
  }, [dragged]);

  const agents = new Map((worktree.agents ?? []).flatMap((agent) => (agent.sessionName ? [[agent.sessionName, agent] as const] : [])));
  const leaves = new Map(paneLeaves(worktree.layout).map((leaf) => [leaf.sessionName, leaf]));
  const focused = focusTarget(layout);
  const change: Arrangement['change'] = (apply) => {
    const next = rearrange(layout, worktree, apply);
    if (next !== layout) setView({ layout: next });
    const target = focusTarget(next);
    if (target !== null && target !== focused) onFocus(target);
  };
  const arrangement: Arrangement = {
    layout, focused, change,
    focus: (session) => { change((draft) => select(draft, session)); if (session === focused) onFocus(session); },
    place: (session, pane, edge) => change((draft) => place(draft, session, pane, edge)),
    agentOf: (session) => agents.get(session),
    titleOf: (session) => {
      const agent = agents.get(session);
      const leaf = leaves.get(session);
      return agent ? agentName(agent, leaf?.title) : leaf ? displayTitle(leaf) : 'shell';
    },
    dragging: dragged !== null && holds(layout, dragged) ? dragged : null,
    endDrag: () => setDragged(null),
    dragSource: (session) => ({
      draggable: true,
      onDragStart: (event) => {
        // A private type, so a text field does not accept the session as text.
        event.dataTransfer.setData('application/x-graftty-session', session);
        event.dataTransfer.effectAllowed = 'move';
        setDragged(session);
      },
      onDragEnd: () => setDragged(null),
    }),
  };
  return { arrangement, view, setView, running };
}
