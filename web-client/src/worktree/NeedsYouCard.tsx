import type { WorktreePanes } from '../paneTypes';
import { NoticeList, QuestionBody } from './QuestionBody';
import { hostLabel } from './hosts';
import { cloudStatus } from './cloud';
import { noticesOf, questionOf } from './status';
import { useWash } from './Wash';
import { WorktreeIcon } from './WorktreeIcon';

export function NeedsYouCard({ worktree, drafts, onOpen }: {
  worktree: WorktreePanes; drafts?: Map<string, string>; onOpen: (session: string | null) => void;
}) {
  const wash = useWash(worktree);
  const question = questionOf(worktree);
  const notices = noticesOf(worktree);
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
      {question ? <QuestionBody key={question.askedAt} worktree={worktree} question={question} drafts={drafts} onOpen={onOpen} /> : null}
      <NoticeList worktreeID={worktree.path} notices={notices} />
    </article>
  );
}
