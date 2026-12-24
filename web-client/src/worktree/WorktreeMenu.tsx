import { useState } from 'react';
import { Dialog } from '../components/Dialog';
import { Menu, type MenuItem } from '../components/Menu';
import { HostError, worktreeCommand, type WorktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { entryIDOf, queueActions } from './status';

type Prompt =
  | { kind: 'rename'; name: string }
  /** `changes` lists what git would discard, once it has refused a plain delete. */
  | { kind: 'delete'; changes?: string }
  | { kind: 'failed'; title: string };

export function WorktreeMenu({ worktree }: { worktree: WorktreePanes }) {
  const [prompt, setPrompt] = useState<Prompt | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const { path: worktreeID, repositoryID, isMainCheckout, sidebar, state } = worktree;
  const close = () => { setPrompt(null); setProblem(null); };

  // `failureTitle` marks a command run straight from the menu. It must leave alone
  // any dialog opened while it was on its way.
  const run = async (command: WorktreeCommand, failureTitle?: string) => {
    setBusy(true);
    setProblem(null);
    try {
      await worktreeCommand(command);
      if (!failureTitle) close();
    } catch (error) {
      if (command.type === 'delete' && !command.force && error instanceof HostError && error.forceAllowed) {
        setPrompt({ kind: 'delete', changes: error.shortStatus ?? error.message });
      } else {
        if (failureTitle) setPrompt({ kind: 'failed', title: failureTitle });
        setProblem(error instanceof Error ? error.message : String(error));
      }
    } finally {
      setBusy(false);
    }
  };

  if (state === 'creating' || state === 'deleting') return null;
  const pinned = sidebar?.isPinned === true;
  const pinItem = (repository: string): MenuItem => ({ title: pinned ? 'Unpin' : 'Pin', run: () => void run(
    { type: 'set_worktree_pinned', repositoryID: repository, worktreeID, isPinned: !pinned }, pinned ? 'Couldn’t unpin' : 'Couldn’t pin') });
  const items: MenuItem[] = [{ title: 'Rename…', run: () => setPrompt({ kind: 'rename', name: worktree.displayName }) }];
  if (worktree.cloud) {
    if (repositoryID) items.push(pinItem(repositoryID));
    // Hiding only takes the agent off the lists. It keeps running, so nothing needs confirming.
    items.push({ title: 'Hide', run: () => void run({ type: 'delete', worktreeID, force: false }, 'Couldn’t hide') });
  } else if (!isMainCheckout && repositoryID) {
    const entryID = entryIDOf(worktree);
    if (state !== 'stale' && entryID) {
      for (const { title, action } of queueActions(worktree)) {
        items.push({ title, run: () => void run(
          { type: 'set_worktree_queue', repositoryID, worktreeID, entryID, queueAction: action }, `Couldn’t ${title.toLowerCase()}`) });
      }
    }
    if (pinned || state !== 'stale') items.push(pinItem(repositoryID));
    if (!pinned && state !== 'stale') items.push({ title: 'Delete…', danger: true, run: () => setPrompt({ kind: 'delete' }) });
  }
  return (
    <>
      <Menu label={`Actions for ${worktree.displayName}`} className="icon-button" items={items}>⋯</Menu>
      {prompt?.kind === 'rename' ? (
        <Dialog title={worktree.cloud ? 'Rename agent' : 'Rename worktree'} action="Rename" busy={busy || !prompt.name.trim()} problem={problem} onClose={close}
                onSubmit={() => void run({ type: 'rename', worktreeID, name: prompt.name.trim() })}>
          <input autoFocus aria-label="Name" value={prompt.name} onFocus={(event) => event.target.select()}
                 onChange={(event) => setPrompt({ kind: 'rename', name: event.target.value })} />
        </Dialog>
      ) : null}
      {prompt?.kind === 'delete' ? (
        <Dialog title={`Delete ${worktree.displayName}?`} action={prompt.changes ? 'Delete anyway' : 'Delete'} danger busy={busy}
                problem={problem} onClose={close}
                onSubmit={() => void run({ type: 'delete', worktreeID, force: prompt.changes !== undefined })}>
          {prompt.changes
            ? <><p>These uncommitted changes will be lost.</p><pre>{prompt.changes}</pre></>
            : <p>This removes the worktree from disk and closes its terminals. The branch stays.</p>}
        </Dialog>
      ) : null}
      {prompt?.kind === 'failed' ? <Dialog title={prompt.title} problem={problem} onClose={close} /> : null}
    </>
  );
}
