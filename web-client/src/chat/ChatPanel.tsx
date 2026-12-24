import { memo, useEffect, useLayoutEffect, useRef, useState } from 'react';
import Markdown from 'react-markdown';
import remarkGfm from 'remark-gfm';
import { keptDraft, useKeepDraft, type Draft } from './keptDrafts';
import {
  slashMatches,
  type Approval, type ChatItem, type ChatQuestion, type ChatRequest, type ChatSnapshot, type Decision,
} from './transcript';
import { useAgentChat, type AgentChat } from './useAgentChat';

const APPROVALS: Record<Approval, string> = {
  accept: 'Allow', acceptForSession: 'Allow for this session', decline: 'Decline', cancel: 'Decline and stop',
};
const MAX_IMAGE_BYTES = 4 * 1024 * 1024;

export function ChatPanel({ worktreePath, agentID, name }: { worktreePath: string; agentID: string; name: string }) {
  const chat = useAgentChat(worktreePath, agentID);
  const { state } = chat;
  if (state.kind === 'connecting') return <div className="chat-empty">Opening conversation…</div>;
  if (state.kind === 'unavailable') return <div className="chat-empty">{state.reason}</div>;
  return (
    <section className="chat" aria-label={`Chat with ${name}`}>
      <Transcript chat={state.chat} name={name} />
      <div className="chat-footer">
        {state.live ? null : <div className="chat-note" role="status">Reconnecting…</div>}
        {state.chat.requests.map((request) => (
          <RequestCard key={request.id} request={request} onAnswer={(decision) => chat.answer(request.id, decision)} />
        ))}
        {(state.chat.queuedMessages ?? []).map((message) => (
          <div key={message.submissionID} className="chat-queued">
            <span>{message.text}</span>
            <button type="button" onClick={() => chat.promoteQueued(message.submissionID)}>Send now</button>
            <button type="button" onClick={() => chat.cancelQueued(message.submissionID)}>Remove</button>
          </div>
        ))}
        {state.chat.endedReason
          ? <div className="chat-note">{state.chat.endedReason}</div>
          : <Composer chat={state.chat} name={name} live={state.live} actions={chat} />}
      </div>
    </section>
  );
}

function Transcript({ chat, name }: { chat: ChatSnapshot; name: string }) {
  const scroller = useRef<HTMLDivElement>(null);
  const following = useRef(true);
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
      {chat.items.map((item) => <Item key={item.id} item={item} />)}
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
    case 'user': return <div className="chat-user">{item.text}</div>;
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

function RequestCard({ request, onAnswer }: { request: ChatRequest; onAnswer: (decision: Decision) => void }) {
  const [sent, setSent] = useState(false);
  const answer = (decision: Decision) => { setSent(true); onAnswer(decision); };
  if (request.questions) return <Questions questions={request.questions} disabled={sent} onAnswer={answer} />;
  const offered = (request.decisions ?? ['accept', 'decline']).filter((decision): decision is Approval => typeof decision === 'string');
  return (
    <div className="chat-request" role="group" aria-label={request.summary}>
      <strong>{request.summary}</strong>
      {request.detail ? <pre>{request.detail}</pre> : null}
      {request.canAnswerInChat
        ? <div className="button-row">{offered.map((decision) => (
            <button key={decision} type="button" disabled={sent} data-primary={decision === 'accept'} onClick={() => answer(decision)}>
              {APPROVALS[decision]}
            </button>
          ))}</div>
        : <div className="chat-note">Answer this in the terminal.</div>}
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

function Composer({ chat, name, live, actions }: { chat: ChatSnapshot; name: string; live: boolean; actions: AgentChat }) {
  const { agentID } = chat.binding;
  const [draft, setDraft] = useState(() => keptDraft(agentID).text);
  const [images, setImages] = useState<Draft['images']>(() => keptDraft(agentID).images);
  const [problem, setProblem] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  useKeepDraft(agentID, { text: draft, images }, sending);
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
    setSending(true);
    setProblem(null);
    const failure = await actions.submit(draft.trim(), {
      ...(mode ? { mode } : {}),
      ...(images.length > 0 ? { images: images.map((image) => image.data) } : {}),
    });
    setSending(false);
    setProblem(failure);
    if (failure === null) { setDraft(''); setImages([]); }
  };
  const attach = async (files: File[]) => {
    const added = await Promise.all(files.map(async (file) => {
      const url = await dataURL(file);
      return { url, data: url.slice(url.indexOf(',') + 1), size: file.size };
    }));
    const all = [...images, ...added];
    if (all.reduce((total, image) => total + image.size, 0) > MAX_IMAGE_BYTES) setProblem('Attachments must total 4 MB or less.');
    else setImages(all);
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
                    onClick={() => setImages(images.filter((_, other) => other !== index))}>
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
        {active ? <button type="button" onClick={actions.interrupt}>Stop</button> : null}
        {active ? <button type="button" disabled={!ready} onClick={() => void send('steer')}>Send now</button> : null}
        <button type="submit" data-primary disabled={!ready}>{active ? 'Queue' : 'Send'}</button>
      </div>
    </form>
  );
}

function dataURL(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
}
