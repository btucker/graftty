import { useState, type DragEvent } from 'react';
import type { Arrangement } from './useArrangement';
import { dropEdge, type Edge } from './workspaceLayout';

const LABELS: Record<Edge | 'inside', string> = {
  left: 'Split left', right: 'Split right', top: 'Split above', bottom: 'Split below', inside: 'Replace',
};

/** Covers a stage pane during a drag and marks the part the session would take.
 *  Mounted for one drag, so the next starts with nothing marked. */
export function StageDrop({ arrangement, pane, dragging }: { arrangement: Arrangement; pane: string; dragging: string }) {
  const [target, setTarget] = useState<Edge | 'inside' | null>(null);
  const edgeAt = (event: DragEvent) => {
    const { left, top, width, height } = event.currentTarget.getBoundingClientRect();
    return dropEdge(event.clientX - left, event.clientY - top, width, height);
  };
  return (
    <div className="stage-drop" data-testid="stage-drop"
         onDragOver={(event) => { event.preventDefault(); setTarget(edgeAt(event) ?? 'inside'); }}
         onDragLeave={() => setTarget(null)}
         onDrop={(event) => { event.preventDefault(); arrangement.endDrag(); arrangement.place(dragging, pane, edgeAt(event)); }}>
      {target ? <div data-place={target}><span>{LABELS[target]}</span></div> : null}
    </div>
  );
}

/** Makes a tab or tile accept a session before or after itself. */
export function useInsertTarget(arrangement: Arrangement, axis: 'x' | 'y', onInsert: (session: string, after: boolean) => void) {
  const [side, setSide] = useState<'before' | 'after' | null>(null);
  const { dragging } = arrangement;
  if (dragging === null) return {};
  const sideAt = (event: DragEvent) => {
    const { left, top, width, height } = event.currentTarget.getBoundingClientRect();
    return (axis === 'x' ? event.clientX - left >= width / 2 : event.clientY - top >= height / 2) ? 'after' : 'before';
  };
  return {
    'data-insert': side ?? undefined,
    onDragOver: (event: DragEvent) => { event.preventDefault(); setSide(sideAt(event)); },
    onDragLeave: (event: DragEvent) => { if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setSide(null); },
    onDrop: (event: DragEvent) => {
      event.preventDefault();
      setSide(null);
      arrangement.endDrag();
      onInsert(dragging, sideAt(event) === 'after');
    },
  };
}
