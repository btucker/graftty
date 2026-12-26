import { useState } from 'react';
import type { RepositoryBranch } from '../host';
import { agoText } from './newWorktree';

const nameOf = (path: string) => path.slice(path.lastIndexOf('/') + 1);

/** A filter over the repository's branches. One that a worktree already has open can't be chosen. */
export function BranchPicker({ branches, selected, onSelect }: {
  branches: RepositoryBranch[] | undefined; selected: RepositoryBranch | null; onSelect: (branch: RepositoryBranch | null) => void;
}) {
  const [filter, setFilter] = useState('');
  const matching = (text: string) => (branches ?? []).filter(({ name }) => name.toLowerCase().includes(text.trim().toLowerCase()));
  const shown = matching(filter);
  const change = (text: string) => {
    setFilter(text);
    const next = matching(text);
    if (!next.some(({ name }) => name === selected?.name)) onSelect(next.find((branch) => !branch.mountedWorktreeID) ?? null);
  };
  return (
    <>
      <input type="text" aria-label="Filter branches" placeholder="Filter branches" value={filter} autoFocus autoComplete="off" autoCorrect="off"
             autoCapitalize="off" spellCheck={false} onChange={(event) => change(event.target.value)} />
      <div className="branches" role="listbox" aria-label="Branches">
        {shown.map((branch) => (
          <button key={branch.name} type="button" role="option" aria-selected={branch.name === selected?.name} disabled={!!branch.mountedWorktreeID}
                  onClick={() => onSelect(branch)}>
            <span>{branch.name}</span>
            <small>{branch.mountedWorktreeID ? <i>in worktree {nameOf(branch.mountedWorktreeID)}</i>
              : branch.pullRequest ? `#${branch.pullRequest.number} · ${branch.pullRequest.title}` : null}</small>
            <time>{agoText(branch.lastCommitDate)}</time>
          </button>
        ))}
        {shown.length === 0 ? <p>{!branches ? 'Loading branches…' : filter.trim() ? 'No matches' : 'No branches'}</p> : null}
      </div>
    </>
  );
}
