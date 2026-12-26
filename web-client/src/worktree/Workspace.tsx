import { useLayoutEffect, useRef, useState, type CSSProperties } from 'react';
import { Dialog } from '../components/Dialog';
import type { MenuItem } from '../components/Menu';
import { HostError, newID, paneCommand, worktreeCommand } from '../host';
import { SplitLayout } from '../panes/SplitLayout';
import { Icon, type IconName } from '../theme/Icon';
import { paneLeaves, type WorktreePanes } from '../paneTypes';
import { PreviewPanel } from '../preview/PreviewPanel';
import { CloudWorkspace } from './CloudWorkspace';
import { AgentsColumn } from './AgentsColumn';
import { Drawer } from './Drawer';
import { hostLabel, isRemote } from './hosts';
import { PaneTile } from './PaneViews';
import { PullRequestBadge } from './PullRequestBadge';
import { Stage } from './Stage';
import { StartWorktree } from './StartWorktree';
import { useArrangement } from './useArrangement';
import { useColumn, useLastLeft } from './useColumn';
import { gallerySessions, hideDrawer, moveToDrawer, openDrawer, select, stagePanes } from './workspaceLayout';
import { HeaderWash, useWash, Watermark } from './Wash';
import { WorktreeIcon } from './WorktreeIcon';
import { useWorktreeActions } from './useWorktreeActions';

export interface WorkspaceProps {
  worktree: WorktreePanes;
  focusedSession: string | null;
  onFocus: (session: string) => void;
}

export function Workspace(props: WorkspaceProps) {
  return props.worktree.cloud ? <CloudWorkspace worktree={props.worktree} /> : <HostWorkspace {...props} />;
}

function HostWorkspace({ worktree, focusedSession, onFocus }: WorkspaceProps) {
  const { arrangement, view, setView, running } = useArrangement(worktree, focusedSession, onFocus);
  const { layout, change } = arrangement;
  const [problem, setProblem] = useState<string | null>(null);
  const [closing, setClosing] = useState<string | null>(null);
  const actions = useWorktreeActions();
  const wash = useWash(worktree);
  const main = useRef<HTMLDivElement>(null);
  const available = useHeight(main);
  const staged = running && layout.root !== null;
  const shells = paneLeaves(worktree.layout);
  const [column, setColumn] = useColumn();
  const since = useLastLeft(worktree.path);
  const chats = view.chat ?? [];

  const attempt = async (work: () => Promise<void>) => {
    setProblem(null);
    try { await work(); } catch (error) { setProblem(error instanceof Error ? error.message : String(error)); }
  };
  // A new pane arrives with a later snapshot; the workspace shows it then.
  const newTerminal = () => attempt(async () => {
    const target = layout.selectedTerminal ?? stagePanes(layout)[0]?.selected;
    if (!target) return;
    const { createdSessionName } = await paneCommand({ type: 'split', target, direction: 'vertical' });
    if (createdSessionName) onFocus(createdSessionName);
  });
  const newAgent = (provider: string) => attempt(async () => {
    const { paneID } = await worktreeCommand({ type: 'add_agent', worktreeID: worktree.path, provider, operationID: newID() });
    if (paneID) onFocus(paneID);
  });
  const closePane = (session: string, confirmed = false) => attempt(async () => {
    try {
      await paneCommand({ type: 'close', target: session, ...(confirmed ? {} : { confirmIfRunning: true }) });
      setClosing(null);
    } catch (error) {
      if (error instanceof HostError && error.code === 'running-process' && !confirmed) setClosing(session);
      else { setClosing(null); throw error; }
    }
  });
  const toggleDrawer = () => {
    if (layout.drawerVisible) { change(hideDrawer); return; }
    change((draft) => { openDrawer(draft); if (draft.selectedTerminal) select(draft, draft.selectedTerminal); });
    if (layout.terminals.length === 0) void newTerminal();
  };
  const setChat = (session: string, on: boolean) =>
    setView({ chat: [...chats.filter((name) => name !== session), ...(on ? [session] : [])] });

  // A shell without a pane header or a drawer tab has no other place for its commands.
  const alone = !running ? undefined : staged ? (stagePanes(layout).length === 1 ? stagePanes(layout)[0].selected : undefined)
    : arrangement.focused ?? shells[0]?.sessionName;
  const shellItems: MenuItem[] = alone && !arrangement.agentOf(alone) ? [
    ...(staged && gallerySessions(layout).length > 0 ? [{ title: 'Move to terminal drawer', run: () => change((draft) => moveToDrawer(draft, alone)) }] : []),
    { title: 'Close terminal', run: () => void closePane(alone) },
  ] : [];

  const lanPorts = (worktree.ports ?? []).filter((port) => port.scope === 'lan');
  return (
    <div className="workspace" style={wash.style}>
      <HeaderWash wash={wash} split={staged && stagePanes(layout).length > 1} />
      <header className="workspace-header">
        <span className="workspace-repo">{worktree.repoDisplayName}</span>
        <WorktreeIcon glyph={wash.glyph} />
        <h1>{worktree.displayName}</h1>
        <span className="workspace-branch">
          {[worktree.displayBranch === worktree.displayName ? null : worktree.displayBranch, hostLabel(worktree)].filter(Boolean).join(' · ')}
        </span>
        {/* The column shows it with the rest of the worktree's state. */}
        {worktree.prBadge && !(column.shown && worktree.sidebar?.brief) ? <PullRequestBadge badge={worktree.prBadge} /> : null}
        {lanPorts.map((port) => isRemote(worktree) ? (
          <span key={port.port} className="wt-pr" title={`Open this port from ${hostLabel(worktree)}. This Mac does not serve it.`}>
            {port.processName} :{port.port}
          </span>
        ) : (
          <a key={port.port} className="wt-pr" href={`http://${window.location.hostname}:${port.port}/`} target="_blank" rel="noreferrer">
            {port.processName} :{port.port}
          </a>
        ))}
        <span className="spacer" />
        <div className="controls">
          {!running ? null : staged
            ? <Toggle label="Terminal" icon="terminal" on={layout.drawerVisible} onClick={toggleDrawer} />
            : <button type="button" className="icon-button" aria-label="New terminal" title="New terminal" onClick={() => void newTerminal()}><Icon name="terminal" /></button>}
          {isRemote(worktree) ? null : <Toggle label="Files" icon="document" on={view.files === true} onClick={() => setView({ files: !view.files })} />}
          <Toggle label="Agents" icon="sidebar" on={column.shown} onClick={() => setColumn({ shown: !column.shown })} />
        </div>
        {actions.menu(worktree, shellItems)}
      </header>
      {actions.dialog}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <div className="workspace-body" style={{ '--column': `${column.shown ? column.width : 0}px` } as CSSProperties}>
        {!running ? <StartWorktree worktree={worktree} /> : staged ? (
          <div className="workspace-main" ref={main}>
            <Stage worktree={worktree} arrangement={arrangement} chats={chats} onChat={setChat} />
            {layout.drawerVisible
              ? <Drawer arrangement={arrangement} available={available} onNew={() => void newTerminal()} onClose={closePane} />
              : null}
          </div>
        ) : (
          <SplitLayout node={worktree.layout!} renderLeaf={(leaf) => (
            <PaneTile session={leaf.sessionName} focused={(arrangement.focused ?? shells[0]?.sessionName) === leaf.sessionName} onFocus={arrangement.focus} />
          )} />
        )}
        {view.files && !isRemote(worktree) ? <PreviewPanel worktreeID={worktree.path} /> : null}
        <Watermark glyph={wash.glyph} />
        {column.shown ? (
          <AgentsColumn worktree={worktree} arrangement={arrangement} chats={chats} onChat={setChat} onClose={closePane} since={since}
                        onNewAgent={running && worktree.installedAgents?.length ? (provider) => void newAgent(provider) : undefined}
                        width={column.width} onWidth={(width) => setColumn({ width })} />
        ) : null}
      </div>
      {closing ? (
        <Dialog title="Close this pane?" action="Close pane" danger onClose={() => setClosing(null)} onSubmit={() => void closePane(closing, true)}>
          <p>Something is still running in it and will be stopped.</p>
        </Dialog>
      ) : null}
    </div>
  );
}

function Toggle({ label, icon, on, onClick }: { label: string; icon: IconName; on: boolean; onClick: () => void }) {
  return <button type="button" className="icon-button" aria-label={label} title={label} aria-pressed={on} onClick={onClick}><Icon name={icon} /></button>;
}

/** An element's height, followed as it changes. */
function useHeight(ref: React.RefObject<HTMLElement | null>): number {
  const [height, setHeight] = useState(0);
  // Runs after every render because the element comes and goes with the stage.
  useLayoutEffect(() => {
    const element = ref.current;
    if (!element) return;
    const measure = () => setHeight(element.clientHeight);
    measure();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  });
  return height;
}
