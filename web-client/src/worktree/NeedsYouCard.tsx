import type { WorktreePanes } from '../paneTypes';
import { QuestionBody, useCommand } from './QuestionBody';
import { hostLabel } from './hosts';
import { cloudStatus } from './cloud';
import { noticesOf, questionOf } from './status';
import { useWash } from './Wash';
import { WorktreeIcon } from './WorktreeIcon';

export function NeedsYouCard({ worktree, onOpen }: { worktree: WorktreePanes; onOpen: (session: string | null) => void }) {
  const wash = useWash(worktree);
  const { busy, problem, run } = useCommand();
  const question = questionOf(worktree);
  const notices = noticesOf(worktree);
  const worktreeID = worktree.path;

  const session = question?.session ?? null;

  return (
    <article className="card" style={wash.style} aria-label={`${worktree.displayName} needs you`}>
      <button type="button" className="card-title" onClick={() => onOpen(session ?? notices[0]?.session ?? null)}>
        <span className="card-names">
          <span>{worktree.displayName}</span>
          <small>{[...new Set([worktree.repoDisplayName, hostLabel(worktree)])].filter(Boolean).join(' · ')}</small>
        </span>
        <WorktreeIcon glyph={wash.glyph} />
      </button>
      {worktree.cloud ? (
        <>
          <p className="card-question">{cloudStatus(worktree.cloud).text}</p>
          <div className="button-row"><button type="button" onClick={() => onOpen(null)}>Open</button></div>
        </>
      ) : null}
      {question ? <QuestionBody key={question.askedAt} worktree={worktree} question={question} onOpen={onOpen} /> : null}
      {notices.map((notice) => (
        <div key={`${notice.scope}:${notice.occurrence.timestampExact}:${notice.text}`} className="card-notice">
          <p>{notice.text}</p>
          <button type="button" disabled={busy} onClick={() => void run({
            type: 'acknowledge_occurrence', worktreeID, occurrence: notice.occurrence, ...(notice.scope ? { paneID: notice.scope } : {}),
          })}>Dismiss</button>
        </div>
      ))}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
    </article>
  );
}
