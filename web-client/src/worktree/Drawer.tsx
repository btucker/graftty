import { Icon } from '../theme/Icon';
import { ArrangeMenu } from './ArrangeMenu';
import { PaneTile } from './PaneViews';
import { ResizeHandle } from './ResizeHandle';
import type { Arrangement } from './useArrangement';
import { clampedDrawerHeight, maxDrawerHeight, MIN_DRAWER_HEIGHT, resizedDrawerHeight } from './workspaceLayout';

/** The worktree's shells, below the stage. */
export function Drawer({ arrangement, available, onNew, onClose, onHide }: {
  arrangement: Arrangement;
  /** The height the stage and the drawer share. */
  available: number; onNew: () => void; onClose: (session: string) => void; onHide: () => void;
}) {
  const { layout, focused, focus, titleOf } = arrangement;
  const { terminals, selectedTerminal: selected } = layout;
  const height = clampedDrawerHeight(layout.drawerHeight, available);
  const max = maxDrawerHeight(available);
  return (
    <section className="drawer" aria-label="Terminals" style={{ height }}>
      <ResizeHandle label="Resize terminals" direction="vertical" inverted value={height} min={Math.min(MIN_DRAWER_HEIGHT, max)} max={max}
                    step={24} pixels={() => 1}
                    onChange={(next) => arrangement.change((draft) => {
                      draft.drawerHeight = resizedDrawerHeight(draft.drawerHeight, next - height, available);
                    })} />
      <div className="pane-bar">
        <div className="tabs" role="tablist" aria-label="Terminals">
          {terminals.map((session) => (
            <button key={session} type="button" role="tab" aria-selected={session === selected} onClick={() => focus(session)}
                    {...arrangement.dragSource(session)}>{titleOf(session)}</button>
          ))}
        </div>
        <button type="button" className="icon-button" aria-label="New terminal" onClick={onNew}><Icon name="plus" /></button>
        <span className="spacer" />
        {selected ? <ArrangeMenu key={selected} arrangement={arrangement} session={selected} /> : null}
        {selected ? <button type="button" className="icon-button" aria-label="Close terminal" title="Close terminal" onClick={() => onClose(selected)}><Icon name="close" size={14} /></button> : null}
        <button type="button" className="icon-button" aria-label="Hide terminal drawer" title="Hide terminal drawer" onClick={onHide}><Icon name="down" /></button>
      </div>
      <div className="pane-content">
        {selected
          ? <PaneTile session={selected} focused={focused === selected} onFocus={focus} />
          : <div className="desktop-empty"><button type="button" className="button" onClick={onNew}>New terminal</button></div>}
      </div>
    </section>
  );
}
