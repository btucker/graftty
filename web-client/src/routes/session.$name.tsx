import { useLayoutEffect, useRef } from 'react';
import { Link, useParams } from '@tanstack/react-router';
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
import { useWorkspaceState } from '../worktree/useWorkspaceState';
import { paneLeaves, type AgentSession, type WorktreePanes } from '../paneTypes';

export function SessionPage() {
  const { name } = useParams({ from: '/session/$name' });
  const state = useWorktreePanes();
  const worktree = (state.kind === 'ready' ? state.worktrees : [])
    .find((candidate) => paneLeaves(candidate.layout).some((leaf) => leaf.sessionName === name)) ?? null;
  useLeaveWorktree(worktree);
  // Attaching resizes the session, so wait to learn whether this one is shown as Chat.
  if (state.kind === 'loading') return <div className="picker-status">Loading…</div>;
  const agent = worktree && workspaceOf(worktree).staged.find((candidate) => candidate.sessionName === name && candidate.chatAvailable);
  if (worktree && agent) return <AgentSessionPage key={name} worktree={worktree} agent={agent} session={name} />;
  return <TerminalPane key={name} sessionName={name} />;
}

function AgentSessionPage({ worktree, agent, session }: { worktree: WorktreePanes; agent: AgentSession; session: string }) {
  const [view, setView] = useWorkspaceState(worktree.path);
  const chats = view.chat ?? [];
  const chat = chats.includes(session);
  const others = chats.filter((other) => other !== session);
  // The terminal and the composer fill this page, so it is the page that must end above the keyboard.
  const page = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const abort = new AbortController();
    fitToVisibleViewport(page.current!, abort.signal);
    return () => abort.abort();
  }, []);
  return (
    <div className="compact-session" ref={page}>
      <div className="pane-bar">
        <Link to="/" className="icon-button" aria-label="Back to worktrees"><Icon name="left" /></Link>
        <strong>{agentName(agent)}</strong>
        <span className="spacer" />
        <ViewSwitch chat={chat} onChat={(on) => setView({ chat: on ? [...others, session] : others })} />
      </div>
      <div className="pane-content">
        {chat
          ? <ChatPanel key={agent.id} worktreePath={worktree.path} agentID={agent.id} conversationID={agent.chatConversationID}
                       name={agentName(agent)} canPreview={!isRemote(worktree)} question={chatQuestion(worktree, session)}
                       onTerminal={() => setView({ chat: others })} />
          : <TerminalPane sessionName={session} fit="container" />}
      </div>
    </div>
  );
}
