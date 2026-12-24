import { useLayoutEffect, useRef, useState } from 'react';
import { Dialog } from '../components/Dialog';
import { Menu } from '../components/Menu';
import { HostError, newID, paneCommand, worktreeCommand } from '../host';
import { SplitLayout } from '../panes/SplitLayout';
import { Icon, ProviderIcon, type IconName } from '../theme/Icon';
import { paneLeaves, type WorktreePanes } from '../paneTypes';
import { PreviewPanel } from '../preview/PreviewPanel';
import { CloudWorkspace } from './CloudWorkspace';
import { ContextPanel } from './ContextPanel';
import { Drawer } from './Drawer';
import { Gallery, galleryAgents, PROVIDERS } from './Gallery';
import { hostLabel, isRemote } from './hosts';
import { PaneTile } from './PaneViews';
import { Stage } from './Stage';
import { StartWorktree } from './StartWorktree';
import { useArrangement } from './useArrangement';
import { hideDrawer, openDrawer, select, showsGallery, stagePanes, toggleGallery } from './workspaceLayout';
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
  const agents = galleryAgents(worktree, arrangement);
  const agentCount = agents.working.length + agents.finished.length;
  const galleryShown = showsGallery(layout, agentCount);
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

  const installed = worktree.installedAgents ?? [];
  const lanPorts = (worktree.ports ?? []).filter((port) => port.scope === 'lan');
  return (
    <div className="workspace" style={wash.style}>
      <HeaderWash wash={wash} tabs={staged} />
      <header className="workspace-header">
        <span className="workspace-repo">{worktree.repoDisplayName}</span>
        <WorktreeIcon glyph={wash.glyph} />
        <h1>{worktree.displayName}</h1>
        <span className="workspace-branch">
          {[worktree.displayBranch === worktree.displayName ? null : worktree.displayBranch, hostLabel(worktree)].filter(Boolean).join(' · ')}
        </span>
        {worktree.prBadge
          ? <a className="wt-pr" data-state={worktree.prBadge.state} data-checks={worktree.prBadge.checks} href={worktree.prBadge.url} target="_blank" rel="noreferrer">
              <Icon name="pull" size={13} />#{worktree.prBadge.number} {worktree.prBadge.state}
            </a>
          : null}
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
        {running && installed.length > 0
          ? <Menu label="New agent" className="button" items={installed.map((provider) => (
              { title: PROVIDERS[provider] ?? provider, icon: <ProviderIcon provider={provider} />, run: () => void newAgent(provider) }))}><Icon name="plus" size={14} />New agent</Menu>
          : null}
        <div className="controls">
          {!running ? null : staged
            ? <Toggle label="Terminal" icon="terminal" on={layout.drawerVisible} onClick={toggleDrawer} />
            : <button type="button" className="icon-button" aria-label="New terminal" title="New terminal" onClick={() => void newTerminal()}><Icon name="terminal" /></button>}
          {running && agentCount > 0
            ? <Toggle label="Agents" icon="agents" on={galleryShown} onClick={() => change((draft) => toggleGallery(draft, agentCount))} /> : null}
          {isRemote(worktree) ? null : <Toggle label="Files" icon="document" on={view.files === true} onClick={() => setView({ files: !view.files })} />}
          <Toggle label="Context" icon="sidebar" on={view.context === true} onClick={() => setView({ context: !view.context })} />
        </div>
        {actions.menu(worktree)}
      </header>
      {actions.dialog}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <div className="workspace-body">
        {!running ? <StartWorktree worktree={worktree} /> : staged ? (
          <div className="workspace-main" ref={main}>
            <Stage worktree={worktree} arrangement={arrangement} chats={chats} onChat={setChat} onClose={closePane} />
            {layout.drawerVisible
              ? <Drawer arrangement={arrangement} available={available} onNew={() => void newTerminal()} onClose={closePane} />
              : null}
          </div>
        ) : (
          <SplitLayout node={worktree.layout!} renderLeaf={(leaf) => (
            <PaneTile session={leaf.sessionName} focused={(arrangement.focused ?? shells[0]?.sessionName) === leaf.sessionName} onFocus={arrangement.focus} />
          )} />
        )}
        <Watermark glyph={wash.glyph} />
        {running && agentCount > 0 && galleryShown ? <Gallery worktree={worktree} arrangement={arrangement} /> : null}
        {view.files && !isRemote(worktree) ? <PreviewPanel worktreeID={worktree.path} /> : null}
        {view.context ? <ContextPanel worktree={worktree} /> : null}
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
