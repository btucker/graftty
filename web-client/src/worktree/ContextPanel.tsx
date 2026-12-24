import type { WorktreePanes } from '../paneTypes';
import { useHistory } from './useHistory';

/** Swift reference dates count from 2001-01-01. */
const dateOf = (timestamp: number) => new Date((timestamp + 978_307_200) * 1000);

export function ContextPanel({ worktree }: { worktree: WorktreePanes }) {
  const brief = worktree.sidebar?.brief;
  const history = useHistory(worktree);
  if (!brief) return <aside className="context" aria-label="Context"><p>No agent has described this work yet.</p></aside>;
  return (
    <aside className="context" aria-label="Context">
      <h2>{brief.title}</h2>
      {brief.context ? <p>{brief.context}</p> : null}
      {brief.completed ? <><h3>Now</h3><p>{brief.completed}</p></> : null}
      {brief.next ? <><h3>Next</h3><p>{brief.next}</p></> : null}
      {brief.decisions.length > 0 ? <><h3>Decisions</h3><ul>{brief.decisions.map((text) => <li key={text}>{text}</li>)}</ul></> : null}
      {history.length > 0 ? (
        <>
          <h3>History</h3>
          <ol>
            {[...history].sort((a, b) => b.timestamp - a.timestamp).map((entry) => (
              <li key={entry.id}>
                <time dateTime={dateOf(entry.timestamp).toISOString()}>
                  {dateOf(entry.timestamp).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })}
                </time>
                <strong>{entry.title}</strong>
                {entry.completed && entry.completed !== entry.title ? <p>{entry.completed}</p> : null}
              </li>
            ))}
          </ol>
        </>
      ) : null}
    </aside>
  );
}
