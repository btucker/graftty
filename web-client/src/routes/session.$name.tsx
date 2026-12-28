import { useLayoutEffect, useRef, useState } from 'react';
import { Link, Navigate, useParams } from '@tanstack/react-router';
import { ChatPanel } from '../chat/ChatPanel';
import { TerminalPane } from '../components/TerminalPane';
import { fitToVisibleViewport } from '../components/visibleViewport';
import { Icon } from '../theme/Icon';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { isRemote } from '../worktree/hosts';
import { ViewSwitch } from '../worktree/PaneViews';
import { chatQuestion } from '../worktree/QuestionBody';
import { agentName, workspaceOf } from '../worktree/status';
import { useLeaveWorktree } from '../worktree/useLeaveWorktree';
import { usePaneClose } from '../worktree/usePaneClose';
import { useWorkspaceState } from '../worktree/useWorkspaceState';
import { displayTitle, paneLeaves, type WorktreePanes } from '../paneTypes';

export function SessionPage() {
  const { name } = useParams({ from: '/session/$name' });
  const state = useWorktreePanes();
  const worktree = (state.kind === 'ready' ? state.worktrees : [])
    .find((candidate) => paneLeaves(candidate.layout).some((leaf) => leaf.sessionName === name)) ?? null;
  useLeaveWorktree(worktree);
  // Attaching resizes the session, so wait to learn whether this one is shown as Chat.
  if (state.kind === 'loading') return <div className="picker-status">Loading…</div>;
  return <CompactSession key={name} worktree={worktree} session={name} />;
}

function CompactSession({ worktree, session }: { worktree: WorktreePanes | null; session: string }) {
  const [problem, setProblem] = useState<string | null>(null);
  const [closed, setClosed] = useState(false);
  const { closePane, dialog } = usePaneClose(setProblem, () => setClosed(true));
  const workspace = worktree && workspaceOf(worktree);
  const agent = workspace?.staged.find((candidate) => candidate.sessionName === session && candidate.chatAvailable);
  const shell = workspace?.shells.find((leaf) => leaf.sessionName === session);
  const [view, setView] = useWorkspaceState(worktree?.path ?? '');
  const chats = view.chat ?? [];
  const chat = !!agent && chats.includes(session);
  const others = chats.filter((other) => other !== session);
  // The terminal and the composer fill this page, so it is the page that must end above the keyboard.
  const page = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const abort = new AbortController();
    fitToVisibleViewport(page.current!, abort.signal);
    return () => abort.abort();
  }, []);
  if (closed) return <Navigate to="/" replace />;
  return (
    <div className="compact-session" ref={page}>
      <div className="pane-bar">
        <Link to="/" className="icon-button" aria-label="Back to worktrees"><Icon name="left" /></Link>
        <strong>{agent ? agentName(agent) : shell ? displayTitle(shell) : 'Terminal'}</strong>
        <span className="spacer" />
        {agent ? <ViewSwitch chat={chat} onChat={(on) => setView({ chat: on ? [...others, session] : others })} /> : null}
        {shell ? <button type="button" className="icon-button" aria-label="Close terminal" title="Close terminal"
                         onClick={() => closePane(session)}><Icon name="close" /></button> : null}
      </div>
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <div className="pane-content">
        {worktree && agent && chat
          ? <ChatPanel key={agent.id} worktreePath={worktree.path} agentID={agent.id} conversationID={agent.chatConversationID}
                       name={agentName(agent)} canPreview={!isRemote(worktree)} question={chatQuestion(worktree, session)}
                       onTerminal={() => setView({ chat: others })} />
          : <TerminalPane sessionName={session} fit="container" />}
      </div>
      {dialog}
    </div>
  );
}
