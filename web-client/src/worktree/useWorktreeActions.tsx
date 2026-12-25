import { useState, type ReactNode } from 'react';
import { Dialog } from '../components/Dialog';
import { Menu, type MenuItem } from '../components/Menu';
import { Icon } from '../theme/Icon';
import { HostError, worktreeCommand, type WorktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { entryIDOf, queueActions } from './status';

type Prompt =
  | { kind: 'rename'; name: string }
  /** `changes` lists what git would discard, once it has refused a plain delete. */
  | { kind: 'delete'; changes?: string }
  | { kind: 'failed'; title: string };

/** The menu for a worktree's row, and the one dialog those menus open. The dialog outlives the row that opened it. */
export function useWorktreeActions(): { menu: (worktree: WorktreePanes, extra?: MenuItem[]) => ReactNode; dialog: ReactNode } {
  const [open, setOpen] = useState<{ worktree: WorktreePanes; prompt: Prompt } | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const close = () => { setOpen(null); setProblem(null); };

  // `failureTitle` marks a command run straight from the menu. It must leave alone
  // any dialog opened while it was on its way.
  const run = async (worktree: WorktreePanes, command: WorktreeCommand, failureTitle?: string) => {
    setBusy(true);
    setProblem(null);
    try {
      await worktreeCommand(command);
      if (!failureTitle) close();
    } catch (error) {
      if (command.type === 'delete' && !command.force && error instanceof HostError && error.forceAllowed) {
        setOpen({ worktree, prompt: { kind: 'delete', changes: error.shortStatus ?? error.message } });
      } else {
        if (failureTitle) setOpen({ worktree, prompt: { kind: 'failed', title: failureTitle } });
        setProblem(error instanceof Error ? error.message : String(error));
      }
    } finally {
      setBusy(false);
    }
  };

  const menu = (worktree: WorktreePanes, extra: MenuItem[] = []) => {
    const { path: worktreeID, repositoryID, isMainCheckout, sidebar, state } = worktree;
    if (state === 'creating' || state === 'deleting') return null;
    const ask = (prompt: Prompt) => () => { setProblem(null); setOpen({ worktree, prompt }); };
    const items: MenuItem[] = [...extra, { title: 'Rename…', run: ask({ kind: 'rename', name: worktree.displayName }) }];
    const pinned = sidebar?.isPinned === true;
    const pin = () => run(worktree, { type: 'set_worktree_pinned', repositoryID: repositoryID!, worktreeID, isPinned: !pinned },
      pinned ? 'Couldn’t unpin' : 'Couldn’t pin');
    const pinItem: MenuItem = { title: pinned ? 'Unpin' : 'Pin', run: () => void pin() };
    if (worktree.cloud) {
      if (repositoryID) items.push(pinItem);
      // Hiding only takes the agent off the lists. It keeps running, so nothing needs confirming.
      items.push({ title: 'Hide', run: () => void run(worktree, { type: 'delete', worktreeID, force: false }, 'Couldn’t hide') });
    } else if (!isMainCheckout && repositoryID) {
      const entryID = entryIDOf(worktree);
      if (state !== 'stale' && entryID) {
        for (const { title, action } of queueActions(worktree)) {
          items.push({ title, run: () => void run(worktree,
            { type: 'set_worktree_queue', repositoryID, worktreeID, entryID, queueAction: action }, `Couldn’t ${title.toLowerCase()}`) });
        }
      }
      if (pinned || state !== 'stale') items.push(pinItem);
      if (!pinned && state !== 'stale') items.push({ title: 'Delete…', danger: true, run: ask({ kind: 'delete' }) });
    }
    return <Menu label={`Actions for ${worktree.displayName}`} className="icon-button" items={items}><Icon name="more" /></Menu>;
  };

  const dialog = () => {
    if (!open) return null;
    const { worktree, prompt } = open;
    const worktreeID = worktree.path;
    switch (prompt.kind) {
      case 'rename':
        return (
          <Dialog title={worktree.cloud ? 'Rename agent' : 'Rename worktree'} action="Rename" busy={busy || !prompt.name.trim()} problem={problem} onClose={close}
                  onSubmit={() => void run(worktree, { type: 'rename', worktreeID, name: prompt.name.trim() })}>
            <input autoFocus aria-label="Name" value={prompt.name} onFocus={(event) => event.target.select()}
                   onChange={(event) => setOpen({ worktree, prompt: { kind: 'rename', name: event.target.value } })} />
          </Dialog>
        );
      case 'delete':
        return (
          <Dialog title={`Delete ${worktree.displayName}?`} action={prompt.changes ? 'Delete anyway' : 'Delete'} danger busy={busy}
                  problem={problem} onClose={close}
                  onSubmit={() => void run(worktree, { type: 'delete', worktreeID, force: prompt.changes !== undefined })}>
            {prompt.changes
              ? <><p>These uncommitted changes will be lost.</p><pre>{prompt.changes}</pre></>
              : <p>This removes the worktree from disk and closes its terminals. The branch stays.</p>}
          </Dialog>
        );
      case 'failed':
        return <Dialog title={prompt.title} problem={problem} onClose={close} />;
    }
  };
  return { menu, dialog: dialog() };
}
