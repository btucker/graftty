import { useEffect, useState } from 'react';
import { ChatPanel } from '../chat/ChatPanel';
import { Dialog } from '../components/Dialog';
import { Menu } from '../components/Menu';
import { TerminalPane } from '../components/TerminalPane';
import { HostError, newID, paneCommand, worktreeCommand } from '../host';
import { SplitLayout } from '../panes/SplitLayout';
import { displayTitle, paneLeaves, type AgentSession, type PaneLeaf, type WorktreePanes } from '../paneTypes';
import { CloudWorkspace } from './CloudWorkspace';
import { ContextPanel } from './ContextPanel';
import { hostLabel, isRemote } from './hosts';
import { StartWorktree } from './StartWorktree';
import { WorktreeIcon } from './WorktreeIcon';
import { useWorktreeActions } from './useWorktreeActions';
import { agentName, questionOf, workspaceOf } from './status';
import { useWorkspaceState } from './useWorkspaceState';

const PROVIDERS: Record<string, string> = { claude: 'Claude', codex: 'Codex', antigravity: 'Antigravity' };

export interface WorkspaceProps {
  worktree: WorktreePanes;
  focusedSession: string | null;
  onFocus: (session: string) => void;
}

export function Workspace(props: WorkspaceProps) {
  return props.worktree.cloud ? <CloudWorkspace worktree={props.worktree} /> : <HostWorkspace {...props} />;
}

function HostWorkspace({ worktree, focusedSession, onFocus }: WorkspaceProps) {
  const [view, setView] = useWorkspaceState(worktree.path);
  const [problem, setProblem] = useState<string | null>(null);
  const [closing, setClosing] = useState<string | null>(null);
  const actions = useWorktreeActions();
  const { staged, finished, shells } = workspaceOf(worktree);
  const running = worktree.state === 'running' && worktree.layout !== null;

  // Focus follows the live panes: a closed session falls back rather than leaving an empty stage.
  const stage = staged.find((agent) => agent.sessionName === focusedSession)
    ?? staged.find((agent) => agent.sessionName === view.session) ?? staged[0];
  const shell = shells.find((leaf) => leaf.sessionName === focusedSession)
    ?? shells.find((leaf) => leaf.sessionName === view.shell) ?? shells[0];
  const shellFocused = shell !== undefined && shell.sessionName === focusedSession;
  const hasStage = stage !== undefined;
  const stageFocused = hasStage && stage.sessionName === focusedSession;
  const drawerOpen = hasStage && shell !== undefined && (view.drawer === true || shellFocused);
  // The sidebar only moves the focus. Remember its choice, so the stage and drawer keep it once the focus moves on.
  useEffect(() => {
    if (!focusedSession) return;
    if (stageFocused) setView({ session: focusedSession });
    else if (shellFocused) setView({ shell: focusedSession, ...(hasStage ? { drawer: true } : {}) });
  }, [focusedSession, stageFocused, shellFocused, hasStage, setView]);

  const attempt = async (work: () => Promise<void>) => {
    setProblem(null);
    try { await work(); } catch (error) { setProblem(error instanceof Error ? error.message : String(error)); }
  };
  const focusShell = (session: string) => { setView({ shell: session, drawer: true }); onFocus(session); };
  const focusAgent = (session: string) => { setView({ session }); onFocus(session); };
  const newTerminal = () => attempt(async () => {
    const target = shell?.sessionName ?? stage?.sessionName;
    if (!target) return;
    const { createdSessionName } = await paneCommand({ type: 'split', target, direction: 'vertical' });
    if (createdSessionName) focusShell(createdSessionName);
  });
  const newAgent = (provider: string) => attempt(async () => {
    const { paneID } = await worktreeCommand({ type: 'add_agent', worktreeID: worktree.path, provider, operationID: newID() });
    if (paneID) focusAgent(paneID);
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
    if (!shell) { void newTerminal(); return; }
    if (!drawerOpen) { focusShell(shell.sessionName); return; }
    setView({ drawer: false });
    if (shellFocused && stage?.sessionName) onFocus(stage.sessionName);
  };

  const installed = worktree.installedAgents ?? [];
  const lanPorts = (worktree.ports ?? []).filter((port) => port.scope === 'lan');
  return (
    <div className="workspace">
      <header className="workspace-header">
        <WorktreeIcon worktree={worktree} />
        <h1>{worktree.displayName}</h1>
        <span className="workspace-branch">{[worktree.displayBranch, hostLabel(worktree)].filter(Boolean).join(' · ')}</span>
        {worktree.prBadge
          ? <a className="wt-pr" data-checks={worktree.prBadge.checks} href={worktree.prBadge.url} target="_blank" rel="noreferrer">
              #{worktree.prBadge.number} {worktree.prBadge.state}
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
              { title: PROVIDERS[provider] ?? provider, run: () => void newAgent(provider) }))}>+ Agent</Menu>
          : null}
        {running ? <button type="button" className="button" aria-pressed={stage ? drawerOpen : undefined}
                           onClick={stage ? toggleDrawer : () => void newTerminal()}>{stage ? 'Terminal' : '+ Terminal'}</button> : null}
        <button type="button" className="button" aria-pressed={view.context === true}
                onClick={() => setView({ context: !view.context })}>Context</button>
        {actions.menu(worktree)}
      </header>
      {actions.dialog}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <div className="workspace-body">
        {!running ? <StartWorktree worktree={worktree} /> : stage ? (
          <div className="workspace-main">
            <Stage worktree={worktree} agent={stage} focused={!shellFocused} chat={(view.chat ?? []).includes(stage.sessionName!)}
                   onFocus={focusAgent} onClose={closePane}
                   onChat={(on) => setView({ chat: [...(view.chat ?? []).filter((name) => name !== stage.sessionName), ...(on ? [stage.sessionName!] : [])] })} />
            {drawerOpen && shell ? (
              <Drawer shells={shells} selected={shell.sessionName} focused={shellFocused} onSelect={focusShell}
                      onNew={() => void newTerminal()} onClose={closePane} />
            ) : null}
          </div>
        ) : (
          <SplitLayout node={worktree.layout!} renderLeaf={(leaf) => (
            <PaneTile session={leaf.sessionName} focused={shell?.sessionName === leaf.sessionName} onFocus={onFocus} />
          )} />
        )}
        {running && (staged.length > 1 || finished.length > 0)
          ? <Gallery worktree={worktree} staged={staged} finished={finished} selected={stage?.sessionName} onSelect={focusAgent} />
          : null}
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

export function PaneTile({ session, focused, onFocus }: { session: string; focused: boolean; onFocus: (session: string) => void }) {
  return (
    <div className="pane-tile" data-focused={focused} onMouseDown={() => onFocus(session)}>
      <TerminalPane key={session} sessionName={session} role="interactive" fit="container" autoFocus={focused} />
    </div>
  );
}

export function ViewSwitch({ chat, onChat }: { chat: boolean; onChat: (on: boolean) => void }) {
  return (
    <div className="switch" role="group" aria-label="View">
      <button type="button" aria-pressed={!chat} onClick={() => onChat(false)}>Terminal</button>
      <button type="button" aria-pressed={chat} onClick={() => onChat(true)}>Chat</button>
    </div>
  );
}

function Stage({ worktree, agent, focused, chat, onFocus, onChat, onClose }: {
  worktree: WorktreePanes; agent: AgentSession; focused: boolean; chat: boolean;
  onFocus: (session: string) => void; onChat: (on: boolean) => void; onClose: (session: string) => void;
}) {
  const session = agent.sessionName!;
  const showsChat = chat && agent.chatAvailable === true;
  return (
    <section className="stage" aria-label={agentName(agent)}>
      <div className="pane-bar">
        <strong>{agentName(agent)}</strong>
        {agent.role ? <span className="pane-role">{agent.role}</span> : null}
        <span className="spacer" />
        {agent.chatAvailable ? <ViewSwitch chat={showsChat} onChat={onChat} /> : null}
        <button type="button" className="icon-button" aria-label={`Close ${agentName(agent)}`} onClick={() => onClose(session)}>×</button>
      </div>
      <div className="pane-content">
        {showsChat
          ? <ChatPanel key={agent.id} worktreePath={worktree.path} agentID={agent.id} conversationID={agent.chatConversationID}
                       name={agentName(agent)} />
          : <PaneTile session={session} focused={focused} onFocus={onFocus} />}
      </div>
    </section>
  );
}

function Drawer({ shells, selected, focused, onSelect, onNew, onClose }: {
  shells: PaneLeaf[]; selected: string; focused: boolean;
  onSelect: (session: string) => void; onNew: () => void; onClose: (session: string) => void;
}) {
  return (
    <section className="drawer" aria-label="Terminals">
      <div className="pane-bar">
        <div className="tabs" role="tablist">
          {shells.map((leaf) => (
            <button key={leaf.sessionName} type="button" role="tab" aria-selected={leaf.sessionName === selected}
                    onClick={() => onSelect(leaf.sessionName)}>{displayTitle(leaf)}</button>
          ))}
        </div>
        <button type="button" className="icon-button" aria-label="New terminal" onClick={onNew}>+</button>
        <span className="spacer" />
        <button type="button" className="icon-button" aria-label="Close terminal" onClick={() => onClose(selected)}>×</button>
      </div>
      <div className="pane-content"><PaneTile session={selected} focused={focused} onFocus={onSelect} /></div>
    </section>
  );
}

function Gallery({ worktree, staged, finished, selected, onSelect }: {
  worktree: WorktreePanes; staged: AgentSession[]; finished: AgentSession[]; selected?: string; onSelect: (session: string) => void;
}) {
  const busy = new Set(paneLeaves(worktree.layout).filter((leaf) => leaf.isBusy).map((leaf) => leaf.sessionName));
  const asking = questionOf(worktree);
  return (
    <aside className="gallery" aria-label="Agents">
      {staged.map((agent) => {
        const session = agent.sessionName!;
        const question = asking?.session === session ? asking.text : null;
        return (
          <button key={agent.id} type="button" className="agent-tile" aria-pressed={session === selected} onClick={() => onSelect(session)}>
            <span className="agent-name">
              {question || busy.has(session) ? <i className="dot" data-kind={question ? 'asking' : 'working'} /> : null}
              {agentName(agent)}
            </span>
            <small>{question ?? agent.nowSummary ?? agent.role ?? PROVIDERS[agent.provider] ?? agent.provider}</small>
          </button>
        );
      })}
      {finished.length > 0 ? (
        <details>
          <summary>Finished <small>{finished.length}</small></summary>
          {finished.map((agent) => (
            <div key={agent.id} className="agent-tile" data-finished>
              <span className="agent-name">{agentName(agent)}</span>
              <small>{agent.result ?? agent.nowSummary ?? 'Finished'}</small>
            </div>
          ))}
        </details>
      ) : null}
    </aside>
  );
}
