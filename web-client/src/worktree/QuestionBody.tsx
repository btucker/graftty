import { useState } from 'react';
import { worktreeCommand, type WorktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { QuestionFiles } from '../preview/QuestionFiles';
import { hostLabel, isRemote } from './hosts';
import { questionOf, type WorktreeNotice, type WorktreeQuestion } from './status';

/** Runs one worktree command at a time and keeps why the last one failed. */
export function useCommand() {
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const run = async (command: WorktreeCommand) => {
    setBusy(true);
    setProblem(null);
    try {
      await worktreeCommand(command);
      return true;
    } catch (error) {
      setProblem(error instanceof Error ? error.message : String(error));
      return false;
    } finally {
      setBusy(false);
    }
  };
  return { busy, problem, run };
}

/** What an agent asked when it stopped, with its choices. `onOpen` is left out where the agent is already on screen. */
export function QuestionBody({ worktree, question, drafts, onOpen }: {
  worktree: WorktreePanes; question: WorktreeQuestion; onOpen?: (session: string | null) => void;
  /** Typed answers by question, for a caller that can take this off screen and bring it back. */
  drafts?: Map<string, string>;
}) {
  const draftKey = `${worktree.path}:${question.askedAt}`;
  const [draft, setDraft] = useState(() => drafts?.get(draftKey) ?? '');
  const write = (text: string) => { setDraft(text); drafts?.set(draftKey, text); };
  const { busy, problem, run } = useCommand();
  const worktreeID = worktree.path;
  const { session } = question;
  const answer = async (text: string) => {
    if (session && await run({ type: 'answer_request', worktreeID, paneID: session, occurrence: question.occurrence, text })) write('');
  };
  return (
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
                    onClick={() => void answer(option.label)}>
              <span>{option.label}</span>
              {option.cost ? <small>{option.cost}</small> : null}
            </button>
          ))}
          <form className="card-answer" onSubmit={(event) => { event.preventDefault(); if (draft.trim()) void answer(draft.trim()); }}>
            <input aria-label="Your answer" placeholder="Type an answer" value={draft} disabled={busy}
                   onChange={(event) => write(event.target.value)} />
            <button type="submit" disabled={busy || !draft.trim()}>Send</button>
          </form>
        </>
      ) : null}
      <div className="button-row">
        {onOpen ? <button type="button" onClick={() => onOpen(session)}>Open</button> : null}
        {question.canAnswer && session
          ? <button type="button" disabled={busy} onClick={() => void run({ type: 'explain_request', worktreeID, paneID: session })}>Explain more</button>
          : null}
        <button type="button" disabled={busy} onClick={() => void run({
          type: 'acknowledge_occurrence', worktreeID, occurrence: question.occurrence,
          ...(question.scope ? { paneID: question.scope } : {}),
        })}>Dismiss</button>
      </div>
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
    </>
  );
}

/** Results to read, each with a way to clear it. */
export function NoticeList({ worktreeID, notices }: { worktreeID: string; notices: WorktreeNotice[] }) {
  const { busy, problem, run } = useCommand();
  return (
    <>
      {notices.map((notice) => (
        <div key={`${notice.scope}:${notice.occurrence.timestampExact}:${notice.text}`} className="card-notice">
          <p>{notice.text}</p>
          <button type="button" disabled={busy} onClick={() => void run({
            type: 'acknowledge_occurrence', worktreeID, occurrence: notice.occurrence, ...(notice.scope ? { paneID: notice.scope } : {}),
          })}>Dismiss</button>
        </div>
      ))}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
    </>
  );
}

/** A stopped agent's question, to show in its own Chat. A live provider prompt has its own card there. */
export function chatQuestion(worktree: WorktreePanes, session: string) {
  const question = questionOf(worktree);
  return question?.canAnswer && question.session === session
    ? <QuestionBody key={question.askedAt} worktree={worktree} question={question} /> : null;
}
