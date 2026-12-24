import type { ReactNode } from 'react';
import { ChatPanel } from '../chat/ChatPanel';
import type { WorktreePanes } from '../paneTypes';
import { cloudStatus } from './cloud';
import { hostLabel } from './hosts';
import { WorktreeIcon } from './WorktreeIcon';
import { WorktreeMenu } from './WorktreeMenu';

/** A cloud agent's conversation. It has no folder, panes or terminal. `back` makes it a phone's whole page. */
export function CloudWorkspace({ worktree, back }: { worktree: WorktreePanes; back?: ReactNode }) {
  return (
    <div className={back ? 'workspace compact-session' : 'workspace'}>
      <header className="workspace-header">
        {back}
        <WorktreeIcon worktree={worktree} />
        <h1>{worktree.displayName}</h1>
        <span className="workspace-branch">{hostLabel(worktree)} · {cloudStatus(worktree.cloud!).text}</span>
        <span className="spacer" />
        <WorktreeMenu worktree={worktree} />
      </header>
      <p className="workspace-note">This agent runs in the cloud, so it has no terminal.</p>
      <div className="workspace-body">
        <div className="workspace-main">
          {/* The row names the conversation, so the host ignores the agent ID. */}
          <ChatPanel key={worktree.path} worktreePath={worktree.path} agentID="cloud" name={worktree.displayName} />
        </div>
      </div>
    </div>
  );
}
