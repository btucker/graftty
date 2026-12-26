import { Link, useParams } from '@tanstack/react-router';
import { Icon } from '../theme/Icon';
import { useWorktreePanes } from '../hooks/useWorktreePanes';
import { PaneOverview } from '../panes/PaneOverview';
import { CloudWorkspace } from '../worktree/CloudWorkspace';
import { StartWorktree } from '../worktree/StartWorktree';
import { useLeaveWorktree } from '../worktree/useLeaveWorktree';

export function WorktreeDetailPage() {
  const { path } = useParams({ from: '/worktree/$path' });
  const worktreePath = decodeURIComponent(path);
  const state = useWorktreePanes();
  const worktree = state.kind === 'ready'
    ? state.worktrees.find((w) => w.path === worktreePath) ?? null
    : null;
  useLeaveWorktree(worktree);
  if (worktree?.cloud) {
    return <CloudWorkspace worktree={worktree} back={<Link to="/" className="icon-button" aria-label="Back to worktrees"><Icon name="left" /></Link>} />;
  }
  if (worktree && !worktree.layout) return <StartWorktree worktree={worktree} />;
  return <PaneOverview layout={worktree?.layout ?? null} />;
}
