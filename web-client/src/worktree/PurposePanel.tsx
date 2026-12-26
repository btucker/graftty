import { useState } from 'react';
import type { WorktreePanes } from '../paneTypes';
import { ageOf, changesSince, dateOf, lineageOf, totalChurn } from './agentCards';
import { PullRequestBadge } from './PullRequestBadge';
import { Lines } from './Steps';

const day = (timestamp: number) => dateOf(timestamp).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
const LATEST = { purposes: 3, changes: 2 };

/** What the worktree is for and where it stands. `leadShown` leaves out what the lead agent's card already says. */
export function PurposePanel({ worktree, leadShown, since }: { worktree: WorktreePanes; leadShown: boolean; since: number | null }) {
  const brief = worktree.sidebar?.brief;
  if (!brief) return null;
  const agents = worktree.agents ?? [];
  const lines = totalChurn(worktree.stats);
  const lineage = lineageOf(agents);
  return (
    <section className="purpose" aria-label="Purpose">
      <h2>{brief.title}</h2>
      {!leadShown && brief.completed.trim() ? <p>{brief.completed}</p> : null}
      {brief.next.trim() ? <p className="purpose-next"><b>Next →</b> {brief.next}</p> : null}
      <SinceYouLeft worktree={worktree} since={since} />
      {lines || worktree.prBadge ? (
        <div className="purpose-facts">
          {lines ? <Lines {...lines} /> : null}
          {worktree.prBadge ? <PullRequestBadge badge={worktree.prBadge} /> : null}
        </div>
      ) : null}
      {lineage ? <small>{lineage}</small> : null}
      <About worktree={worktree} leadShown={leadShown} />
    </section>
  );
}

/** Why the work matters, what is settled and how the purpose changed, one press away. */
function About({ worktree, leadShown }: { worktree: WorktreePanes; leadShown: boolean }) {
  const [allPurposes, setAllPurposes] = useState(false);
  const brief = worktree.sidebar!.brief!;
  const why = brief.context?.trim();
  const decisions = brief.decisions.filter((text) => text.trim());
  const changes = brief.purposeChanges ?? [];
  const purposes = changes.length > 1 ? changes : [];
  // The lead's card carries the history as its steps.
  const history = leadShown ? [] : [...brief.history].sort((a, b) => b.timestamp - a.timestamp);
  const holds = [
    why && 'Why',
    decisions.length > 0 && `${decisions.length} ${decisions.length === 1 ? 'decision' : 'decisions'}`,
    purposes.length > 0 && `${purposes.length} purposes`,
    history.length > 0 && 'History',
  ].filter(Boolean);
  if (holds.length === 0) return null;
  const hidden = allPurposes ? 0 : Math.max(0, purposes.length - LATEST.purposes);
  return (
    <details className="purpose-about">
      <summary>{holds.join(' · ')}</summary>
      {why ? <p>{why}</p> : null}
      {decisions.length > 0 ? <><h3>Settled decisions</h3><ul>{decisions.map((text) => <li key={text}>{text}</li>)}</ul></> : null}
      {purposes.length > 0 ? (
        <>
          <h3>Purpose</h3>
          {hidden > 0 ? <button type="button" className="steps-more" onClick={() => setAllPurposes(true)}>{hidden} earlier</button> : null}
          <ol>{purposes.slice(hidden).map((change, index) => <li key={index}><time>{day(change.timestamp)}</time>{change.title}</li>)}</ol>
        </>
      ) : null}
      {history.length > 0 ? (
        <>
          <h3>History</h3>
          <ol>
            {history.map((entry) => (
              <li key={entry.id} title={entry.completed}><time dateTime={dateOf(entry.timestamp).toISOString()}>{day(entry.timestamp)}</time>{entry.title}</li>
            ))}
          </ol>
        </>
      ) : null}
    </details>
  );
}

function SinceYouLeft({ worktree, since }: { worktree: WorktreePanes; since: number | null }) {
  const [all, setAll] = useState(false);
  const changes = changesSince(worktree.agents ?? [], since);
  if (since === null || changes.length === 0) return null;
  const hidden = all ? 0 : Math.max(0, changes.length - LATEST.changes);
  const age = ageOf(since);
  return (
    <div className="purpose-since">
      <h3>Since you’ve been gone · {age === 'now' ? '1m' : age}</h3>
      {changes.slice(0, changes.length - hidden).map((change) => (
        <p key={change.id}>
          <span>{change.subject}:</span> {change.now}
          <small>{change.kind === 'revise' && change.was ? <><s>{change.was}</s> · {change.author}</> : `Added · ${change.author}`}</small>
        </p>
      ))}
      {hidden > 0 ? <button type="button" className="steps-more" onClick={() => setAll(true)}>{hidden} more</button> : null}
    </div>
  );
}
