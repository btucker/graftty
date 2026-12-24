import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import Markdown from 'react-markdown';
import remarkGfm from 'remark-gfm';
import {
  slashMatches,
  type Approval, type ChatItem, type ChatQuestion, type ChatRequest, type ChatSnapshot, type Decision,
} from './transcript';
import { useDraft } from './drafts';
import { imagesProblem, pngImage } from './images';
import { promptParts, visibleItems } from './prompt';
import { useAgentChat, type AgentChat } from './useAgentChat';

const APPROVALS: Record<Approval, string> = {
  accept: 'Allow', acceptForSession: 'Allow for this session', decline: 'Decline', cancel: 'Decline and stop',
};

export function ChatPanel({ worktreePath, agentID, conversationID, name }: {
  worktreePath: string; agentID: string; conversationID: string | undefined; name: string;
}) {
  const chat = useAgentChat(worktreePath, agentID, conversationID);
  const composer = useDraft(`${worktreePath}\n${agentID}`);
  const { state } = chat;
  const report = async (outcome: Promise<string | null>) => {
    const [, change] = composer;
    change(() => ({ problem: null }));
    const problem = await outcome;
    change(() => ({ problem }));
  };
  if (state.kind === 'connecting') return <div className="chat-empty">Opening conversation…</div>;
  if (state.kind === 'unavailable') {
    return <div className="chat-empty"><p>{state.reason}</p><button type="button" className="button" onClick={chat.retry}>Try again</button></div>;
  }
  return (
    <section className="chat" aria-label={`Chat with ${name}`}>
      <Transcript chat={state.chat} name={name} />
      <div className="chat-footer">
        {state.live ? null : <div className="chat-note" role="status">{state.reason ? `${state.reason} ` : ''}Reconnecting…</div>}
        {state.chat.requests.map((request) => (
          <RequestCard key={request.id} request={request} live={state.live} onAnswer={(decision) => chat.answer(request.id, decision)} />
        ))}
        {(state.chat.queuedMessages ?? []).map((message) => (
          <div key={message.submissionID} className="chat-queued">
            <span>{message.text}</span>
            <button type="button" onClick={() => void report(chat.promoteQueued(message.submissionID))}>Send now</button>
            <button type="button" onClick={() => void report(chat.cancelQueued(message.submissionID))}>Remove</button>
          </div>
        ))}
        {state.chat.endedReason
          ? <div className="chat-note">{state.chat.endedReason}</div>
          : <Composer chat={state.chat} name={name} live={state.live} composer={composer} onSubmit={chat.submit}
                      onStop={() => void report(chat.interrupt())} />}
      </div>
    </section>
  );
}

function Transcript({ chat, name }: { chat: ChatSnapshot; name: string }) {
  const scroller = useRef<HTMLDivElement>(null);
  const following = useRef(true);
  const items = useMemo(() => visibleItems(chat.items), [chat.items]);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (element && following.current) element.scrollTop = element.scrollHeight;
  }, [chat.items]);
  // A request card, a longer draft or the terminal drawer can take space from below.
  useEffect(() => {
    const element = scroller.current;
    if (!element) return;
    const observer = new ResizeObserver(() => { if (following.current) element.scrollTop = element.scrollHeight; });
    observer.observe(element);
    return () => observer.disconnect();
  }, []);
  return (
    <div className="chat-scroll" ref={scroller} onScroll={(event) => {
      const { scrollHeight, scrollTop, clientHeight } = event.currentTarget;
      following.current = scrollHeight - scrollTop - clientHeight < 40;
    }}>
      {chat.items.length === 0 ? <div className="chat-empty">Send {name} a message to begin.</div> : null}
      {items.map((item) => <Item key={item.id} item={item} />)}
      {chat.turnState === 'active' ? <div className="chat-working" role="status">Working…</div> : null}
    </div>
  );
}

const PLUGINS = [remarkGfm];
const LINKS = {
  a: ({ href, children }: { href?: string; children?: React.ReactNode }) =>
    <a href={href} target="_blank" rel="noreferrer">{children}</a>,
};

// Memoized because streaming re-renders the list for every few characters.
const Item = memo(function Item({ item }: { item: ChatItem }) {
  switch (item.kind) {
    case 'user': return promptParts(item.text).map(({ from, text }, index) => (from === undefined
      ? <div key={index} className="chat-user">{text}</div>
      : <details key={index} className="chat-step chat-peer"><summary>{from} sent a note</summary><p>{text}</p></details>));
    case 'agent': return <div className="chat-agent"><Markdown remarkPlugins={PLUGINS} components={LINKS}>{item.text}</Markdown></div>;
    case 'notice': return <div className="chat-note">{item.text}</div>;
    default:
      if (!item.detail) return <div className="chat-step" data-running={!item.isComplete}>{item.text}</div>;
      return (
        <details className="chat-step" data-running={!item.isComplete}>
          <summary>{item.text}</summary>
          <pre>{item.detail}</pre>
        </details>
      );
  }
});

function RequestCard({ request, live, onAnswer }: {
  request: ChatRequest; live: boolean; onAnswer: (decision: Decision) => Promise<string | null>;
}) {
  const [sent, setSent] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const disabled = sent || !live;
  const answer = async (decision: Decision) => {
    setSent(true);
    setProblem(null);
    const refusal = await onAnswer(decision);
    // An accepted answer leaves the card disabled until the agent settles the request.
    if (refusal !== null) { setSent(false); setProblem(refusal); }
  };
  const notice = problem ? <div className="form-problem" role="alert">{problem}</div> : null;
  if (request.questions) {
    return <><Questions questions={request.questions} disabled={disabled} onAnswer={(answers) => void answer(answers)} />{notice}</>;
  }
  const offered = (request.decisions ?? ['accept', 'decline']).filter((decision): decision is Approval => typeof decision === 'string');
  return (
    <div className="chat-request" role="group" aria-label={request.summary}>
      <strong>{request.summary}</strong>
      {request.detail ? <pre>{request.detail}</pre> : null}
      {request.canAnswerInChat
        ? <div className="button-row">{offered.map((decision) => (
            <button key={decision} type="button" disabled={disabled} data-primary={decision === 'accept'} onClick={() => void answer(decision)}>
              {APPROVALS[decision]}
            </button>
          ))}</div>
        : <div className="chat-note">Answer this in the terminal.</div>}
      {notice}
    </div>
  );
}

function Questions({ questions, disabled, onAnswer }: {
  questions: ChatQuestion[]; disabled: boolean; onAnswer: (answers: Record<string, string[]>) => void;
}) {
  const [picked, setPicked] = useState<Record<string, string[]>>({});
  const [typed, setTyped] = useState<Record<string, string>>({});
  const answers = Object.fromEntries(questions.map((question) => {
    const text = typed[question.id]?.trim();
    const labels = picked[question.id] ?? [];
    // One answer unless the question takes several; typing replaces the choice.
    return [question.id, text ? (question.multiSelect ? [...labels.filter((label) => label !== text), text] : [text]) : labels];
  }));
  const toggle = (question: ChatQuestion, label: string) => {
    if (!question.multiSelect) setTyped((all) => ({ ...all, [question.id]: '' }));
    setPicked((all) => {
      const current = all[question.id] ?? [];
      if (!question.multiSelect) return { ...all, [question.id]: [label] };
      return { ...all, [question.id]: current.includes(label) ? current.filter((value) => value !== label) : [...current, label] };
    });
  };
  return (
    <form className="chat-request" onSubmit={(event) => { event.preventDefault(); onAnswer(answers); }}>
      {questions.map((question) => (
        <fieldset key={question.id} disabled={disabled}>
          <legend>{question.text}</legend>
          {question.options.map((option) => (
            <button key={option.label} type="button" className="choice" aria-pressed={answers[question.id].includes(option.label)}
                    onClick={() => toggle(question, option.label)}>
              <span>{option.label}</span>
              {option.description ? <small>{option.description}</small> : null}
            </button>
          ))}
          {question.allowsText
            ? <input aria-label={`Your answer to: ${question.text}`} placeholder="Or type an answer" value={typed[question.id] ?? ''}
                     onChange={(event) => setTyped((all) => ({ ...all, [question.id]: event.target.value }))} />
            : null}
        </fieldset>
      ))}
      <div className="button-row">
        <button type="submit" data-primary disabled={disabled || Object.values(answers).some((values) => values.length === 0)}>Send answer</button>
      </div>
    </form>
  );
}

function Composer({ chat, name, live, composer, onSubmit, onStop }: {
  chat: ChatSnapshot; name: string; live: boolean; composer: ReturnType<typeof useDraft>; onSubmit: AgentChat['submit']; onStop: () => void;
}) {
  const [{ text: draft, images, problem }, change] = composer;
  const setDraft = (text: string) => change(() => ({ text }));
  const [sending, setSending] = useState(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const active = chat.turnState !== 'idle';
  const matches = slashMatches(draft, chat.commands).slice(0, 8);
  const ready = live && !sending && (draft.trim() !== '' || images.length > 0);

  useEffect(() => {
    const element = field.current;
    if (!element) return;
    element.style.height = 'auto';
    element.style.height = `${Math.min(element.scrollHeight, 200)}px`;
  }, [draft]);

  const send = async (mode: 'steer' | 'queue' | undefined) => {
    if (!ready) return;
    // A refused message comes back beside whatever was attached since.
    const tooMuch = imagesProblem(images);
    if (tooMuch) { change(() => ({ problem: tooMuch })); return; }
    setSending(true);
    // Empty the field now: a slow terminal can take seconds, and the next message may already be on its way.
    change(() => ({ text: '', images: [], problem: null }));
    const failure = await onSubmit(draft.trim(), {
      ...(mode ? { mode } : {}),
      ...(images.length > 0 ? { images: images.map((image) => image.data) } : {}),
    });
    setSending(false);
    if (failure === null) return;
    change((now) => ({ text: [draft, now.text].filter(Boolean).join('\n\n'), images: [...images, ...now.images], problem: failure }));
  };
  const attach = async (files: File[]) => {
    const added = await Promise.all(files.map(pngImage)).catch(() => null);
    change((now) => {
      if (!added) return { problem: 'That image could not be read.' };
      const all = [...now.images, ...added];
      const tooMuch = imagesProblem(all);
      return tooMuch ? { problem: tooMuch } : { images: all, problem: null };
    });
  };
  const choose = (invocation: string) => { setDraft(`${invocation} `); field.current?.focus(); };

  return (
    <form className="composer" onSubmit={(event) => { event.preventDefault(); void send(active ? 'queue' : undefined); }}>
      {matches.length > 0 ? (
        <div className="composer-commands">
          {matches.map((command) => (
            <button key={command.name} type="button" onClick={() => choose(command.invocation)}>
              <span>{command.invocation}</span><small>{command.description}</small>
            </button>
          ))}
        </div>
      ) : null}
      {images.length > 0 ? (
        <div className="composer-images">
          {images.map((image, index) => (
            <button key={index} type="button" aria-label={`Remove image ${index + 1}`}
                    onClick={() => change((now) => ({ images: now.images.filter((other) => other !== image) }))}>
              <img src={image.url} alt="" />
            </button>
          ))}
        </div>
      ) : null}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <textarea ref={field} rows={1} aria-label={`Message ${name}`} placeholder={`Message ${name}`} value={draft}
                onChange={(event) => setDraft(event.target.value)}
                onPaste={(event) => {
                  const files = [...event.clipboardData.files].filter((file) => file.type.startsWith('image/'));
                  if (files.length === 0 || !chat.supportsImages) return;
                  event.preventDefault();
                  void attach(files);
                }}
                onKeyDown={(event) => {
                  // Return also confirms an input method's composition.
                  if (event.nativeEvent.isComposing) return;
                  if (event.key === 'Tab' && matches.length > 0) {
                    event.preventDefault();
                    choose(matches[0].invocation);
                  } else if (event.key === 'Enter' && !event.shiftKey) {
                    event.preventDefault();
                    void send(active ? 'queue' : undefined);
                  }
                }} />
      <div className="button-row">
        {active ? <button type="button" onClick={onStop}>Stop</button> : null}
        {active ? <button type="button" disabled={!ready} onClick={() => void send('steer')}>Send now</button> : null}
        <button type="submit" data-primary disabled={!ready}>{active ? 'Queue' : 'Send'}</button>
      </div>
    </form>
  );
}
