import { useState } from 'react';
import { worktreeCommand, type WorktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { QuestionFiles } from '../preview/QuestionFiles';
import { hostLabel, isRemote } from './hosts';
import { cloudStatus } from './cloud';
import { noticesOf, questionOf } from './status';
import { WorktreeIcon } from './WorktreeIcon';

export function NeedsYouCard({ worktree, onOpen }: { worktree: WorktreePanes; onOpen: (session: string | null) => void }) {
  const [draft, setDraft] = useState('');
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const question = questionOf(worktree);
  const notices = noticesOf(worktree);
  const worktreeID = worktree.path;

  const run = async (command: WorktreeCommand) => {
    setBusy(true);
    setProblem(null);
    try {
      await worktreeCommand(command);
      setDraft('');
    } catch (error) {
      setProblem(error instanceof Error ? error.message : String(error));
    } finally {
      setBusy(false);
    }
  };
  const session = question?.session ?? null;
  const answer = (text: string) => {
    if (question && session) void run({ type: 'answer_request', worktreeID, paneID: session, occurrence: question.occurrence, text });
  };

  return (
    <article className="card" aria-label={`${worktree.displayName} needs you`}>
      <button type="button" className="card-title" onClick={() => onOpen(session ?? notices[0]?.session ?? null)}>
        <WorktreeIcon worktree={worktree} />
        <span>{worktree.displayName}</span>
        <small>{[...new Set([worktree.repoDisplayName, hostLabel(worktree)])].filter(Boolean).join(' · ')}</small>
      </button>
      {worktree.cloud ? (
        <>
          <p className="card-question">{cloudStatus(worktree.cloud).text}</p>
          <div className="button-row"><button type="button" onClick={() => onOpen(null)}>Open</button></div>
        </>
      ) : null}
      {question ? (
        <>
          <p className="card-question">{question.text}</p>
          {question.background ? <p className="card-background">{question.background}</p> : null}
          {/* An open document closes when another question takes this one's place. */}
          <QuestionFiles key={question.askedAt} worktreeID={worktreeID} host={isRemote(worktree) ? hostLabel(worktree) : null}
                         document={{ question: question.text, files: question.files, previewID: question.previewID }} />
          {question.canAnswer && session ? (
            <>
              {question.options.map((option) => (
                <button key={option.label} type="button" className="choice" data-suggested={option.suggested} disabled={busy}
                        onClick={() => answer(option.label)}>
                  <span>{option.label}</span>
                  {option.cost ? <small>{option.cost}</small> : null}
                </button>
              ))}
              <form className="card-answer" onSubmit={(event) => { event.preventDefault(); if (draft.trim()) answer(draft.trim()); }}>
                <input aria-label="Your answer" placeholder="Type an answer" value={draft} disabled={busy}
                       onChange={(event) => setDraft(event.target.value)} />
                <button type="submit" disabled={busy || !draft.trim()}>Send</button>
              </form>
            </>
          ) : null}
          <div className="button-row">
            <button type="button" onClick={() => onOpen(session)}>Open</button>
            {question.canAnswer && session
              ? <button type="button" disabled={busy} onClick={() => void run({ type: 'explain_request', worktreeID, paneID: session })}>Explain more</button>
              : null}
            <button type="button" disabled={busy} onClick={() => void run({
              type: 'acknowledge_occurrence', worktreeID, occurrence: question.occurrence,
              ...(question.scope ? { paneID: question.scope } : {}),
            })}>Dismiss</button>
          </div>
        </>
      ) : null}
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
