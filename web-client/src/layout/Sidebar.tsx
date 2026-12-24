import { Fragment, useState, type ReactNode } from 'react';
import { paneLeaves, displayTitle, type WorktreePanes } from '../paneTypes';
import type { RepoGroup } from '../hooks/useWorktreePanes';
import { NeedsYouCard } from '../worktree/NeedsYouCard';
import { Icon, ProviderIcon } from '../theme/Icon';
import { useWash } from '../worktree/Wash';
import { WorktreeIcon } from '../worktree/WorktreeIcon';
import { hostLabel } from '../worktree/hosts';
import { useWorktreeActions } from '../worktree/useWorktreeActions';
import { blockerOf, needsYou, questionOf, sectionsOf, statusOf, workspaceOf, type WorktreeSections, type WorktreeStatus } from '../worktree/status';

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
  // Held here because a search can move a card or take it away while its answer is being typed.
  const [drafts] = useState(() => new Map<string, string>());
  const visible = (query.trim() ? searchGroups : groups)
    .map((group) => ({ ...group, worktrees: group.worktrees.filter((wt) => matches(group, wt, query)) }))
    .filter((group) => group.worktrees.length > 0);
  const waiting = needsYou(visible.flatMap((group) => group.worktrees));
  // As on the Mac, a project's pinned tiles come first. Over several projects, nobody should have to scroll to find who waits.
  const needsYouCards = waiting.length > 0 ? (
    <section className="sidebar-waiting">
      <h2>Needs you</h2>
      {waiting.map((wt) => (
        <NeedsYouCard key={`${wt.path}:${questionOf(wt)?.occurrence.timestampExact}`} worktree={wt} drafts={drafts}
                      onOpen={(session) => (session ? onSelectPane(wt.path, session) : onSelectWorktree(wt.path))} />
      ))}
    </section>
  ) : null;
  return (
    <nav className="sidebar" aria-label="Worktrees">
      <input type="search" className="sidebar-search" aria-label="Search worktrees" placeholder="Search" value={query}
             onChange={(event) => setQuery(event.target.value)} />
      {visible.length > 1 ? needsYouCards : null}
      {visible.map((group) => {
        // A waiting worktree is already a card above; a pinned one also keeps its place.
        const sections = sectionsOf(group.worktrees.filter((wt) => !waiting.includes(wt) || wt.isMainCheckout || wt.sidebar?.isPinned));
        const cards = visible.length === 1 ? needsYouCards : null;
        if (!cards && Object.values(sections).every((rows) => rows.length === 0)) return null;
        return (
          <section key={group.key} className="sidebar-repo">
            <h2>{group.repoDisplayName}{group.host ? <> <small>{group.host}</small></> : null}</h2>
            {SECTIONS.map(({ key, title, collapsed }) => {
              const Entry = key === 'pinned' ? PinnedTile : Row;
              const rows = sections[key].map((wt) => <Entry key={wt.path} worktree={wt} host={group.namesHosts ? hostLabel(wt) : null} menu={actions.menu(wt)} {...props} />);
              if (key === 'pinned') {
                const open = sections.pinned.find((wt) => wt.path === props.selectedPath);
                return (
                  <Fragment key={key}>
                    {rows.length > 0 ? (
                      <div className="sidebar-section">
                        <h3>{title}</h3>
                        <div className="shelf">{rows}</div>
                        {open ? <PaneRows worktree={open} {...props} /> : null}
                      </div>
                    ) : null}
                    {cards}
                  </Fragment>
                );
              }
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

type EntryProps = SidebarProps & { worktree: WorktreePanes; host: string | null; menu: ReactNode };

/** A pinned worktree, as the Mac's shelf shows it. Its status is a mark here and words in its tooltip. */
function PinnedTile({ worktree: wt, host, menu, selectedPath, onSelectWorktree }: EntryProps) {
  const wash = useWash(wt);
  const active = wt.path === selectedPath;
  const status = statusOf(wt);
  const text = statusText(status, wt);
  const asking = status.kind === 'question' || status.kind === 'notice';
  return (
    <div className="tile" data-active={active} data-main={wt.isMainCheckout} data-state={wt.state}>
      <button type="button" aria-current={active} title={[wt.displayName, host, text].filter(Boolean).join('\n')} onClick={() => onSelectWorktree(wt.path)}>
        <WorktreeIcon glyph={wash.glyph} />
        <span className="tile-name">
          {asking || status.kind === 'working' ? <i className="dot" data-kind={asking ? 'asking' : 'working'} /> : null}
          <span>{wt.displayName}</span>
        </span>
        {host ? <small>{host}</small> : null}
        {text ? <span className="visually-hidden">{text}</span> : null}
        {wt.state === 'closed' ? <span className="tile-asleep"><Icon name="moon" size={9} /></span> : null}
      </button>
      {menu}
    </div>
  );
}

const MOST_LOGOS = 5;

/** The providers at work in a worktree with several agents. */
function AgentLogos({ worktree }: { worktree: WorktreePanes }) {
  const { staged } = workspaceOf(worktree);
  if (staged.length < 2) return null;
  const leaves = paneLeaves(worktree.layout);
  return (
    <span className="logos" role="img" aria-label={`${staged.length} agents`}>
      {staged.slice(0, MOST_LOGOS).map((agent) => {
        const leaf = leaves.find(({ sessionName }) => sessionName === agent.sessionName);
        const status = leaf?.isBusy ? 'working' : leaf?.attentionSource === 'agentStop' ? 'asking' : undefined;
        return <span key={agent.id} data-status={status}><ProviderIcon provider={agent.provider} size={12} /></span>;
      })}
      {staged.length > MOST_LOGOS ? <small>+{staged.length - MOST_LOGOS}</small> : null}
    </span>
  );
}

function Row({ worktree: wt, host, menu, ...props }: EntryProps) {
  const { selectedPath, onSelectWorktree } = props;
  const wash = useWash(wt);
  const active = wt.path === selectedPath;
  const div = divergence(wt);
  const status = statusOf(wt);
  const text = statusText(status, wt);
  return (
    <div className="wt-block" data-active={active} data-state={wt.state} style={wash.style}>
      <div className="wt-line">
        <button type="button" className="wt-row" data-active={active} aria-current={active} onClick={() => onSelectWorktree(wt.path)}>
          <WorktreeIcon glyph={wash.glyph} />
          <span className="wt-body">
            <span className="wt-title">
              <span className="wt-name" data-main={wt.isMainCheckout}>{wt.displayName}{host ? <> <small>{host}</small></> : null}</span>
              {div ? <span className="wt-divergence">{div}</span> : null}
              {wt.prBadge ? <span className="wt-pr" data-state={wt.prBadge.state} data-checks={wt.prBadge.checks}>#{wt.prBadge.number}</span> : null}
            </span>
            <span className="wt-detail">
              <AgentLogos worktree={wt} />
              {text
                ? <span className="wt-status" data-kind={status.kind} data-unread={status.kind === 'summary' && status.unread}>{text}</span>
                : wt.displayBranch && wt.displayBranch !== wt.displayName ? <span className="wt-status">{wt.displayBranch}</span> : null}
            </span>
          </span>
        </button>
        {menu}
      </div>
      {active ? <PaneRows worktree={wt} {...props} /> : null}
    </div>
  );
}

function PaneRows({ worktree: wt, focusedSessionName, onSelectPane }: SidebarProps & { worktree: WorktreePanes }) {
  if (wt.state !== 'running') return null;
  return paneLeaves(wt.layout).map((leaf) => (
    <button key={leaf.sessionName} type="button" className="pane-row" data-busy={leaf.isBusy}
            data-focused={focusedSessionName === leaf.sessionName} onClick={() => onSelectPane(wt.path, leaf.sessionName)}>
      {displayTitle(leaf)}
    </button>
  ));
}
