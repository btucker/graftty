import { useState } from 'react';
import type { Approval, ChatQuestion, ChatRequest, Decision } from './transcript';

const APPROVALS: [Approval, string][] = [['accept', 'Approve'], ['acceptForSession', 'Approve for session'], ['decline', 'Decline']];
const HEADINGS: Record<ChatRequest['kind'], string> = {
  commandApproval: 'Run command?', fileChangeApproval: 'Apply file changes?', other: 'Agent needs an answer',
};
/** Stand-ins a provider sends when it has nothing to add to the heading. */
const EMPTY_SUMMARIES = ['', 'The agent is waiting for an answer', 'Apply file changes', 'Run a command'];

type Progress = 'idle' | 'sending' | 'sent';

export function RequestCard({ request, live, onAnswer, onTerminal }: {
  request: ChatRequest; live: boolean; onAnswer: (decision: Decision) => Promise<string | null>; onTerminal?: () => void;
}) {
  const [progress, setProgress] = useState<Progress>('idle');
  const [problem, setProblem] = useState<string | null>(null);
  const disabled = progress !== 'idle' || !live;
  const answer = async (decision: Decision) => {
    setProgress('sending');
    setProblem(null);
    const refusal = await onAnswer(decision);
    // An accepted answer leaves the card disabled until the agent settles the request.
    setProgress(refusal === null ? 'sent' : 'idle');
    setProblem(refusal);
    if (refusal === null) answers.delete(request.id);
  };
  const status = (
    <>
      {progress === 'idle' ? null : <span role="status">{progress === 'sent' ? 'Sent' : 'Sending…'}</span>}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
    </>
  );
  if (request.questions) {
    return <Questions id={request.id} questions={request.questions} disabled={disabled} status={status} onAnswer={(all) => void answer(all)} />;
  }
  const heading = HEADINGS[request.kind];
  const offered = APPROVALS.filter(([decision]) => (request.decisions ?? ['accept', 'decline']).includes(decision));
  const summary = request.summary.trim();
  return (
    <div className="chat-request" role="group" aria-label={heading}>
      <strong>{heading}</strong>
      {EMPTY_SUMMARIES.includes(summary) ? null : <p className="chat-request-summary" data-kind={request.kind}>{summary}</p>}
      {request.detail ? <pre>{request.detail}</pre> : null}
      <div className="button-row">
        {status}
        {request.canAnswerInChat
          ? offered.map(([decision, title]) => (
              <button key={decision} type="button" disabled={disabled} data-primary={decision === 'accept'} onClick={() => void answer(decision)}>{title}</button>
            ))
          : onTerminal ? <button type="button" data-primary onClick={onTerminal}>Answer in Terminal</button> : null}
      </div>
    </div>
  );
}

interface Choices { picked: Record<string, string[]>; typed: Record<string, string> }
/** Unsent answers for this visit, so a look at the terminal does not lose them. */
const answers = new Map<string, Choices>();

function Questions({ id, questions, disabled, status, onAnswer }: {
  id: string; questions: ChatQuestion[]; disabled: boolean; status: React.ReactNode; onAnswer: (answers: Record<string, string[]>) => void;
}) {
  const [{ picked, typed }, setChoices] = useState<Choices>(() => answers.get(id) ?? { picked: {}, typed: {} });
  const update = (question: ChatQuestion, labels: string[], text: string) => {
    const next = { picked: { ...picked, [question.id]: labels }, typed: { ...typed, [question.id]: text } };
    answers.set(id, next);
    setChoices(next);
  };
  const textOf = (question: ChatQuestion) => typed[question.id] ?? '';
  const labelsOf = (question: ChatQuestion) => picked[question.id] ?? [];
  const all = Object.fromEntries(questions.map((question) => {
    const labels = question.options.map(({ label }) => label).filter((label) => labelsOf(question).includes(label));
    const text = textOf(question).trim();
    return [question.id, text && !labels.includes(text) ? [...labels, text] : labels];
  }));
  const toggle = (question: ChatQuestion, label: string) => {
    const labels = labelsOf(question);
    const rest = labels.filter((other) => other !== label);
    const isOn = labels.includes(label);
    // One answer unless the question takes several, so a choice replaces typed text.
    if (question.multiSelect) update(question, isOn ? rest : [...labels, label], textOf(question));
    else update(question, isOn ? [] : [label], '');
  };
  return (
    <form className="chat-request" onSubmit={(event) => { event.preventDefault(); onAnswer(all); }}>
      <small className="chat-waiting">Waiting for you</small>
      {questions.map((question) => (
        <fieldset key={question.id} disabled={disabled}>
          <legend>{question.header ? <small>{question.header}</small> : null}{question.text}</legend>
          {question.multiSelect ? <small className="chat-hint">Select all that apply</small> : null}
          {question.options.map((option) => (
            <button key={option.label} type="button" className="choice" aria-pressed={all[question.id].includes(option.label)}
                    onClick={() => toggle(question, option.label)}>
              <span>{option.label}</span>
              {option.description ? <small>{option.description}</small> : null}
            </button>
          ))}
          {question.allowsText
            ? <input aria-label={`Your answer to: ${question.text}`} placeholder={question.options.length > 0 ? 'Or type an answer' : 'Type an answer'}
                     value={textOf(question)} onChange={(event) => update(question, question.multiSelect ? labelsOf(question) : [], event.target.value)} />
            : null}
        </fieldset>
      ))}
      <div className="button-row">
        {status}
        <button type="submit" data-primary disabled={disabled || Object.values(all).some((values) => values.length === 0)}>Send answer</button>
      </div>
    </form>
  );
}
