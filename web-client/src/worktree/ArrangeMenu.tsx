import { useState } from 'react';
import { createPortal } from 'react-dom';
import { Dialog } from '../components/Dialog';
import { Menu, type MenuItem } from '../components/Menu';
import { Icon } from '../theme/Icon';
import type { Arrangement } from './useArrangement';
import { focusedGroup, groupOf, isOnStage, moveToDrawer, removePane, stage, stagePanes, type Edge, type StageGroup } from './workspaceLayout';

/** Every arrangement a drag can make, as commands. */
export function ArrangeMenu({ arrangement, session, items = [] }: { arrangement: Arrangement; session: string; items?: MenuItem[] }) {
  const [moving, setMoving] = useState(false);
  const { layout, change, titleOf, agentOf } = arrangement;
  const group = groupOf(layout, session);
  const onStage = isOnStage(layout, session);
  const target = focusedGroup(layout);
  const places = destinations(layout, session);
  const commands: (MenuItem | false | undefined)[] = [
    group && !onStage && { title: 'Put on stage', run: () => change((draft) => stage(draft, session)) },
    !onStage && target && { title: 'Show beside the stage', run: () => arrangement.place(session, target.id, 'right') },
    places.length > 0 && { title: 'Move to…', run: () => setMoving(true) },
    ...items,
    group && !agentOf(session) && { title: 'Move to terminal drawer', run: () => change((draft) => moveToDrawer(draft, session)) },
    group && onStage && layout.groups.length > 1 && { title: 'Remove from stage', run: () => change((draft) => removePane(draft, group.id)) },
  ];
  // The other panes can close while the dialog is open.
  if (moving && places.length === 0) setMoving(false);
  // Whatever ends something comes last.
  const available = commands.filter((command): command is MenuItem => !!command).sort((a, b) => Number(a.danger ?? false) - Number(b.danger ?? false));
  if (available.length === 0) return null;
  return (
    <>
      <Menu label={`Arrange ${titleOf(session)}`} className="icon-button" items={available}><Icon name="more" /></Menu>
      {/* Outside the tile, so that a drag inside the dialog does not drag the agent. */}
      {moving && places.length > 0 ? createPortal(
        <MoveDialog arrangement={arrangement} session={session} panes={places} onClose={() => setMoving(false)} />, document.body) : null}
    </>
  );
}

/** Panes the session can go to: all but one it already has to itself. */
const destinations = (layout: Arrangement['layout'], session: string) =>
  stagePanes(layout).filter((pane) => pane.sessions.some((other) => other !== session));

const PLACES: [Edge | 'inside', string][] = [
  ['right', 'To its right'], ['left', 'To its left'], ['top', 'Above it'], ['bottom', 'Below it'], ['inside', 'In its place'],
];

function MoveDialog({ arrangement, session, panes, onClose }: {
  arrangement: Arrangement; session: string; panes: StageGroup[]; onClose: () => void;
}) {
  const [chosen, setPane] = useState(panes[0].id);
  const [place, setPlace] = useState<Edge | 'inside'>('right');
  const pane = panes.some(({ id }) => id === chosen) ? chosen : panes[0].id;
  return (
    <Dialog title={`Move ${arrangement.titleOf(session)}`} action="Move" onClose={onClose}
            onSubmit={() => { onClose(); arrangement.place(session, pane, place === 'inside' ? null : place); }}>
      <label className="field">Pane
        <select autoFocus value={pane} onChange={(event) => setPane(event.target.value)}>
          {panes.map(({ id, selected }) => <option key={id} value={id}>{arrangement.titleOf(selected)}</option>)}
        </select>
      </label>
      <label className="field">Place
        <select value={place} onChange={(event) => setPlace(event.target.value as Edge | 'inside')}>
          {PLACES.map(([value, title]) => <option key={value} value={value}>{title}</option>)}
        </select>
      </label>
    </Dialog>
  );
}
