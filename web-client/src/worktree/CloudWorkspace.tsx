import { useLayoutEffect, useRef, type ReactNode } from 'react';
import { ChatPanel } from '../chat/ChatPanel';
import { fitToVisibleViewport } from '../components/visibleViewport';
import type { WorktreePanes } from '../paneTypes';
import { cloudStatus } from './cloud';
import { hostLabel } from './hosts';
import { WorktreeIcon } from './WorktreeIcon';
import { useWorktreeActions } from './useWorktreeActions';

/** A cloud agent's conversation. It has no folder, panes or terminal. `back` makes it a phone's whole page. */
export function CloudWorkspace({ worktree, back }: { worktree: WorktreePanes; back?: ReactNode }) {
  const actions = useWorktreeActions();
  const page = useRef<HTMLDivElement>(null);
  const isPage = back !== undefined;
  useLayoutEffect(() => {
    if (!isPage) return;
    const abort = new AbortController();
    fitToVisibleViewport(page.current!, abort.signal);
    return () => abort.abort();
  }, [isPage]);
  return (
    <div ref={page} className={isPage ? 'workspace compact-session' : 'workspace'}>
      <header className="workspace-header">
        {back}
        <WorktreeIcon worktree={worktree} />
        <h1>{worktree.displayName}</h1>
        <span className="workspace-branch">{hostLabel(worktree)} · {cloudStatus(worktree.cloud!).text}</span>
        <span className="spacer" />
        {actions.menu(worktree)}
      </header>
      {actions.dialog}
      <p className="workspace-note">This agent runs in the cloud, so it has no terminal.</p>
      <div className="workspace-body">
        <div className="workspace-main">
          {/* The row names the conversation, so the host ignores the agent ID. */}
          <ChatPanel key={worktree.path} worktreePath={worktree.path} agentID="cloud" conversationID={undefined} name={worktree.displayName} sendsMidTurn />
        </div>
      </div>
    </div>
  );
}
