import { useState, type ReactNode } from 'react';
import { paneLeaves, displayTitle, type WorktreePanes } from '../paneTypes';
import type { RepoGroup } from '../hooks/useWorktreePanes';
import { NeedsYouCard } from '../worktree/NeedsYouCard';
import { WorktreeIcon } from '../worktree/WorktreeIcon';
import { hostLabel } from '../worktree/hosts';
import { useWorktreeActions } from '../worktree/useWorktreeActions';
import { blockerOf, needsYou, questionOf, sectionsOf, statusOf, type WorktreeSections, type WorktreeStatus } from '../worktree/status';

export interface SidebarProps {
  groups: RepoGroup[];
  /** What a search covers, when that is more than `groups`. */
  searchGroups?: RepoGroup[];
  selectedPath: string | null;
  focusedSessionName: string | null;
  onSelectWorktree: (path: string) => void;
  onSelectPane: (worktreePath: string, sessionName: string) => void;
}

function divergence(wt: WorktreePanes): string | null {
  if (!wt.stats) return null;
  const { ahead, behind } = wt.stats;
  if (ahead === 0 && behind === 0) return null;
  return `↑${ahead} ↓${behind}`;
}

/** A project is shown under its origin's name, which can differ from its folder's, so both count. */
const matches = (group: RepoGroup, wt: WorktreePanes, query: string) =>
  `${group.repoDisplayName} ${wt.repoDisplayName} ${hostLabel(wt) ?? ''} ${wt.displayName} ${wt.displayBranch}`.toLowerCase().includes(query.trim().toLowerCase());

const SECTIONS: { key: keyof WorktreeSections; title: string; collapsed?: boolean }[] = [
  { key: 'pinned', title: 'Pinned' },
  { key: 'working', title: 'Working' },
  { key: 'recent', title: 'Recent' },
  { key: 'blocked', title: 'Blocked', collapsed: true },
  { key: 'archived', title: 'Archive', collapsed: true },
];

export function Sidebar(props: SidebarProps) {
  const { groups, searchGroups = groups, onSelectWorktree, onSelectPane } = props;
  const [query, setQuery] = useState('');
  // Held here because a poll can move a row to another section while its dialog is open.
  const actions = useWorktreeActions();
  const visible = (query.trim() ? searchGroups : groups)
    .map((group) => ({ ...group, worktrees: group.worktrees.filter((wt) => matches(group, wt, query)) }))
    .filter((group) => group.worktrees.length > 0);
  const waiting = needsYou(visible.flatMap((group) => group.worktrees));
  return (
    <nav className="sidebar" aria-label="Worktrees">
      <input type="search" className="sidebar-search" aria-label="Search worktrees" placeholder="Search" value={query}
             onChange={(event) => setQuery(event.target.value)} />
      {waiting.length > 0 ? (
        <section className="sidebar-waiting">
          <h2>Needs you</h2>
          {waiting.map((wt) => (
            <NeedsYouCard key={`${wt.path}:${questionOf(wt)?.occurrence.timestampExact}`} worktree={wt}
                          onOpen={(session) => (session ? onSelectPane(wt.path, session) : onSelectWorktree(wt.path))} />
          ))}
        </section>
      ) : null}
      {visible.map((group) => {
        // A waiting worktree is already a card above; a pinned one also keeps its place.
        const sections = sectionsOf(group.worktrees.filter((wt) => !waiting.includes(wt) || wt.isMainCheckout || wt.sidebar?.isPinned));
        if (Object.values(sections).every((rows) => rows.length === 0)) return null;
        return (
          <section key={group.key} className="sidebar-repo">
            <h2>{group.repoDisplayName}{group.host ? <> <small>{group.host}</small></> : null}</h2>
            {SECTIONS.map(({ key, title, collapsed }) => {
              const rows = sections[key].map((wt) => <Row key={wt.path} worktree={wt} host={group.namesHosts ? hostLabel(wt) : null} menu={actions.menu(wt)} {...props} />);
              if (rows.length === 0) return null;
              if (!collapsed) return <div key={key} className="sidebar-section"><h3>{title}</h3>{rows}</div>;
              const holdsSelection = sections[key].some((wt) => wt.path === props.selectedPath);
              return (
                <details key={`${key}:${query !== '' || holdsSelection}`} className="sidebar-section" open={query !== '' || holdsSelection}>
                  <summary>{title} <small>{rows.length}</small></summary>
                  {rows}
                </details>
              );
            })}
          </section>
        );
      })}
      {visible.length === 0 ? <p className="sidebar-empty">{query.trim() ? 'No matches' : 'No worktrees'}</p> : null}
      {actions.dialog}
    </nav>
  );
}

function statusText(status: WorktreeStatus, wt: WorktreePanes): string | null {
  if (wt.state === 'creating') return 'Creating…';
  if (wt.state === 'deleting') return 'Deleting…';
  if (wt.state === 'stale') return 'Missing on disk';
  const blocker = blockerOf(wt.sidebar?.queue);
  if (blocker?.reason) return blocker.reason;
  if (status.kind === 'none') return null;
  return status.kind === 'working' && !wt.cloud ? `Working · ${status.text}` : status.text;
}

function Row({ worktree: wt, host, menu, selectedPath, focusedSessionName, onSelectWorktree, onSelectPane }: SidebarProps & {
  worktree: WorktreePanes; host: string | null; menu: ReactNode;
}) {
  const active = wt.path === selectedPath;
  const div = divergence(wt);
  const status = statusOf(wt);
  const text = statusText(status, wt);
  return (
    <div className="wt-block" data-active={active} data-state={wt.state}>
      <div className="wt-line">
        <button type="button" className="wt-row" data-active={active} aria-current={active} onClick={() => onSelectWorktree(wt.path)}>
          <WorktreeIcon worktree={wt} />
          <span className="wt-body">
            <span className="wt-name" data-main={wt.isMainCheckout}>{wt.displayName}{host ? <> <small>{host}</small></> : null}</span>
            {text
              ? <span className="wt-status" data-kind={status.kind} data-unread={status.kind === 'summary' && status.unread}>{text}</span>
              : wt.displayBranch && wt.displayBranch !== wt.displayName ? <span className="wt-status">{wt.displayBranch}</span> : null}
          </span>
          {div ? <span className="wt-divergence">{div}</span> : null}
          {wt.prBadge ? <span className="wt-pr" data-checks={wt.prBadge.checks}>#{wt.prBadge.number}</span> : null}
        </button>
        {menu}
      </div>
      {active && wt.state === 'running'
        ? paneLeaves(wt.layout).map((leaf) => (
            <button key={leaf.sessionName} type="button" className="pane-row" data-busy={leaf.isBusy}
                    data-focused={focusedSessionName === leaf.sessionName} onClick={() => onSelectPane(wt.path, leaf.sessionName)}>
              {displayTitle(leaf)}
            </button>
          ))
        : null}
    </div>
  );
}
