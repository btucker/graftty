import { Link, useParams } from '@tanstack/react-router';
import { ChatPanel } from '../chat/ChatPanel';
import { TerminalPane } from '../components/TerminalPane';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { ViewSwitch } from '../worktree/Workspace';
import { agentName, workspaceOf } from '../worktree/status';
import { useWorkspaceState } from '../worktree/useWorkspaceState';
import type { AgentSession, WorktreePanes } from '../paneTypes';

export function SessionPage() {
  const { name } = useParams({ from: '/session/$name' });
  const state = useWorktreePanes();
  for (const worktree of state.kind === 'ready' ? state.worktrees : []) {
    const agent = workspaceOf(worktree).staged.find((candidate) => candidate.sessionName === name && candidate.chatAvailable);
    if (agent) return <AgentSessionPage key={name} worktree={worktree} agent={agent} session={name} />;
  }
  return <TerminalPane key={name} sessionName={name} />;
}

function AgentSessionPage({ worktree, agent, session }: { worktree: WorktreePanes; agent: AgentSession; session: string }) {
  const [view, setView] = useWorkspaceState(worktree.path);
  const chats = view.chat ?? [];
  const chat = chats.includes(session);
  const others = chats.filter((other) => other !== session);
  return (
    <div className="compact-session">
      <div className="pane-bar">
        <Link to="/" className="icon-button" aria-label="Back to worktrees">‹</Link>
        <strong>{agentName(agent)}</strong>
        <span className="spacer" />
        <ViewSwitch chat={chat} onChat={(on) => setView({ chat: on ? [...others, session] : others })} />
      </div>
      <div className="pane-content">
        {chat
          ? <ChatPanel key={agent.id} worktreePath={worktree.path} agentID={agent.id} name={agentName(agent)} />
          : <TerminalPane sessionName={session} fit="container" />}
      </div>
    </div>
  );
}
