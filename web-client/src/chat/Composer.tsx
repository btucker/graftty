import { useEffect, useRef, useState } from 'react';
import { newID } from '../host';
import { attachmentsProblem, draftDocument, pngImage } from './attachments';
import { followTerminal, takeTerminal, type useDraft } from './drafts';
import { claudeProblem, slashMatches, UNCERTAIN, type ChatCommand, type ChatSnapshot, type QueuedMessage } from './transcript';
import type { AgentChat } from './useAgentChat';

const MAX_SHOWN = 60;

export function Composer({ chat, name, live, composer, sendsMidTurn, actions, report, onSend }: {
  chat: ChatSnapshot; name: string; live: boolean; composer: ReturnType<typeof useDraft>; sendsMidTurn: boolean;
  actions: AgentChat; report: (outcome: Promise<string | null>) => Promise<boolean>; onSend: () => void;
}) {
  const [{ text: draft, images, documents, problem, terminalBase, unconfirmed }, change] = composer;
  const setDraft = (text: string) => change(() => ({ text }));
  const [sending, setSending] = useState(false);
  const [stopping, setStopping] = useState(false);
  /** How many drops or pastes are still being read. A message sent now would leave without them. */
  const [attaching, setAttaching] = useState(0);
  /** One queue change at a time: the host answers by message, so a second one would take the first one's answer. */
  const [changingQueue, setChangingQueue] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const [highlighted, setHighlighted] = useState(0);
  const [dismissed, setDismissed] = useState<string | null>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const list = useRef<HTMLDivElement>(null);

  const queue = chat.queuedMessages;
  const hasQueue = queue !== undefined;
  const active = chat.turnState === 'active';
  const isEmpty = draft.trim() === '' && images.length + documents.length === 0;
  const ready = live && !sending && attaching === 0 && !isEmpty;
  // A pending request comes first: the terminal would take the text as its answer.
  const canSend = ready && chat.requests.length === 0 && (chat.turnState === 'idle' || (active && (hasQueue || sendsMidTurn)));
  const canQueue = ready && hasQueue && chat.turnState !== 'idle';
  const canStop = active && hasQueue;
  const canAttach = chat.supportsImages === true || chat.supportsDocuments === true;
  const matches = dismissed === draft ? [] : slashMatches(draft, chat.commands);
  const chosen = matches[Math.min(highlighted, matches.length - 1)];
  const { terminalDraft } = chat;
  const diverged = terminalDraft !== undefined && terminalDraft !== (terminalBase ?? '');

  useEffect(() => { if (terminalDraft !== undefined && !sending) change((now) => followTerminal(now, terminalDraft)); }, [terminalDraft, sending, change]);
  // The transcript can confirm a message after the host gave up waiting for it.
  const arrived = unconfirmed !== undefined
    && (chat.items.some((item) => item.submissionID === unconfirmed.submissionID)
      || queue?.some((message) => message.submissionID === unconfirmed.submissionID) === true);
  useEffect(() => {
    if (!arrived) return;
    change((now) => {
      const sent = now.unconfirmed;
      return {
        // A newer problem, such as a file that could not be read, still stands.
        problem: now.problem === UNCERTAIN ? null : now.problem, unconfirmed: undefined,
        ...(sent && now.text === sent.text ? {
          text: sent.typed,
          images: now.images.filter((image) => !sent.files.includes(image)),
          documents: now.documents.filter((document) => !sent.files.includes(document)),
        } : {}),
      };
    });
  }, [arrived, change]);
  useEffect(() => { setHighlighted(0); }, [draft]);
  useEffect(() => { list.current?.querySelector('[aria-selected="true"]')?.scrollIntoView?.({ block: 'nearest' }); }, [chosen, draft]);
  useEffect(() => {
    const element = field.current;
    if (!element) return;
    element.style.height = 'auto';
    // `scrollHeight` is rounded, so the last fraction of a line would show a scrollbar.
    element.style.height = expanded ? '' : `${Math.min(element.scrollHeight + 1, 200)}px`;
  }, [draft, expanded]);

  const send = async (mode: 'steer' | 'queue') => {
    if (mode === 'queue' ? !canQueue : !canSend) return;
    // A refused message comes back beside whatever was attached since.
    const tooMuch = attachmentsProblem(images, documents);
    if (tooMuch) { change(() => ({ problem: tooMuch })); return; }
    setSending(true);
    setExpanded(false);
    setBrowsing(false);
    onSend();
    // Empty the field now: a slow terminal can take seconds, and the next message may already be on its way.
    change(() => ({ text: '', images: [], documents: [], problem: null, unconfirmed: undefined }));
    const submissionID = newID();
    const failure = await actions.submit(submissionID, draft, {
      ...(hasQueue ? { mode } : {}),
      ...(terminalBase === undefined ? {} : { expectedDraft: terminalBase }),
      ...(images.length > 0 ? { images: images.map((image) => image.data) } : {}),
      ...(documents.length > 0 ? { documents: documents.map(({ name, data }) => ({ name, data })) } : {}),
    });
    setSending(false);
    if (failure === null) return;
    change((now) => {
      const text = [draft, now.text].filter(Boolean).join('\n\n');
      return {
        text, images: [...images, ...now.images], documents: [...documents, ...now.documents],
        problem: chat.binding.agentID.startsWith('claude') ? claudeProblem(failure, draft) : failure,
        ...(failure === UNCERTAIN ? { unconfirmed: { submissionID, text, typed: now.text, files: [...images, ...documents] } } : {}),
      };
    });
  };
  const attach = async (files: File[]) => {
    const isPicture = (file: File) => file.type.startsWith('image/') && chat.supportsImages === true;
    if (!chat.supportsDocuments && !files.every(isPicture)) { change(() => ({ problem: 'This agent cannot take that kind of file.' })); return; }
    setAttaching((count) => count + 1);
    const added = await Promise.all(files.map(async (file) => {
      if (isPicture(file)) {
        // A browser cannot redraw every picture, such as an SVG. That one goes as a file.
        try { return { image: await pngImage(file) }; } catch (error) { if (!chat.supportsDocuments) throw error; }
      }
      return { document: await draftDocument(file) };
    })).catch(() => null);
    setAttaching((count) => count - 1);
    change((now) => {
      if (!added) return { problem: 'That file could not be read.' };
      const all = {
        images: [...now.images, ...added.flatMap(({ image }) => image ?? [])],
        documents: [...now.documents, ...added.flatMap(({ document }) => document ?? [])],
      };
      const tooMuch = attachmentsProblem(all.images, all.documents);
      return tooMuch ? { problem: tooMuch } : { ...all, problem: null };
    });
  };
  const choose = (command: ChatCommand) => { setDraft(`${command.invocation} `); setBrowsing(false); field.current?.focus(); };
  const stop = async () => { setStopping(true); await report(actions.interrupt()); setStopping(false); };
  const changeQueue = async (outcome: Promise<string | null>) => {
    setChangingQueue(true);
    const done = await report(outcome);
    setChangingQueue(false);
    return done;
  };
  const edit = async (message: QueuedMessage) => {
    if (!await changeQueue(actions.cancelQueued(message.submissionID))) return;
    // Keep what was typed while the host took the message back.
    change((now) => ({ text: [message.text, now.text].filter(Boolean).join('\n\n') }));
    field.current?.focus();
  };

  /** Returns whether the key did something here instead of in the field. */
  const handleKey = (key: string, { alt, shift }: { alt: boolean; shift: boolean }): boolean => {
    if (key === 'Enter' && alt && !shift) { void send(canQueue ? 'queue' : 'steer'); return true; }
    if (key === 'Escape' && (browsing || chosen)) { setBrowsing(false); setDismissed(draft); return true; }
    if (chosen) {
      if (key === 'ArrowDown') { setHighlighted(Math.min(highlighted + 1, matches.length - 1)); return true; }
      if (key === 'ArrowUp') { setHighlighted(Math.max(highlighted - 1, 0)); return true; }
      if (key === 'Tab' || (key === 'Enter' && !shift)) { choose(chosen); return true; }
      return false;
    }
    if (key === 'Enter' && !shift) { void send('steer'); return true; }
    const last = queue?.at(-1);
    if (key === 'ArrowUp' && !browsing && draft === '' && isEmpty && last && !changingQueue) { void edit(last); return true; }
    if (key === 'Escape' && draft === '' && isEmpty && canStop && !stopping) { void stop(); return true; }
    return false;
  };

  return (
    <>
      {queue && queue.length > 0 ? (
        <div className="chat-queue" role="group" aria-label="Queued messages">
          <small>Queued</small>
          {queue.map((message) => (
            <div key={message.submissionID} className="chat-queued">
              <span>{message.text}</span>
              <button type="button" disabled={changingQueue} onClick={() => void changeQueue(actions.promoteQueued(message.submissionID))}>Send now</button>
              <button type="button" disabled={changingQueue} onClick={() => void edit(message)}>Edit</button>
              <button type="button" disabled={changingQueue} onClick={() => void changeQueue(actions.cancelQueued(message.submissionID))}>Remove</button>
            </div>
          ))}
        </div>
      ) : null}
      <form className="composer" data-expanded={expanded} onSubmit={(event) => { event.preventDefault(); void send('steer'); }}
            onDragOver={(event) => { if (canAttach && event.dataTransfer.types.includes('Files')) event.preventDefault(); }}
            onDrop={(event) => {
              const files = [...event.dataTransfer.files];
              if (!canAttach || files.length === 0) return;
              event.preventDefault();
              void attach(files);
            }}>
        {browsing || chosen ? (
          <div ref={list} className="composer-commands" role="listbox" aria-label="Commands">
            {(browsing ? chat.commands : matches).map((command) => (
              <button key={command.name} type="button" role="option" aria-selected={command === chosen} onClick={() => choose(command)}>
                <span>{command.invocation}</span>
                {command.argumentHint ? <code>{command.argumentHint}</code> : null}
                <small>{command.description}</small>
              </button>
            ))}
          </div>
        ) : null}
        {images.length + documents.length > 0 ? (
          <div className="composer-images">
            {images.map((image, index) => (
              <button key={index} type="button" aria-label={`Remove image ${index + 1}`}
                      onClick={() => change((now) => ({ images: now.images.filter((other) => other !== image) }))}>
                <img src={image.url} alt="" />
              </button>
            ))}
            {documents.map((document, index) => (
              <button key={index} type="button" className="composer-document" aria-label={`Remove ${document.name}`}
                      onClick={() => change((now) => ({ documents: now.documents.filter((other) => other !== document) }))}>{document.name} ×</button>
            ))}
          </div>
        ) : null}
        {attaching > 0 ? <div className="chat-note" role="status">Attaching…</div> : null}
        {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
        {diverged ? (
          <div className="chat-note chat-terminal-draft" role="status">
            {terminalDraft === '' ? 'The terminal draft changed.' : (
              <>
                <span>The terminal holds “{terminalDraft.length > MAX_SHOWN ? `${terminalDraft.slice(0, MAX_SHOWN)}…` : terminalDraft}”.</span>
                <button type="button" onClick={() => change((now) => takeTerminal(now, terminalDraft))}>Edit it here</button>
                <button type="button" onClick={() => change(() => ({ terminalBase: terminalDraft, problem: null }))}>Replace it when I send</button>
              </>
            )}
          </div>
        ) : null}
        <textarea ref={field} rows={1} aria-label={`Message ${name}`} placeholder={`Message ${name}`} value={draft}
                  onChange={(event) => { setBrowsing(false); setDraft(event.target.value); }}
                  onPaste={(event) => {
                    const files = [...event.clipboardData.files];
                    if (files.length === 0 || !canAttach) return;
                    event.preventDefault();
                    void attach(files);
                  }}
                  onKeyDown={(event) => {
                    // Return also confirms an input method's composition.
                    if (event.nativeEvent.isComposing) return;
                    if (handleKey(event.key, { alt: event.altKey, shift: event.shiftKey })) event.preventDefault();
                  }} />
        <div className="button-row">
          {chat.commands.length > 0
            ? <button type="button" aria-label="Commands" aria-pressed={browsing} title="Commands" onClick={() => setBrowsing(!browsing)}>/</button> : null}
          {canAttach ? (
            <>
              <button type="button" aria-label="Attach files" title="Attach files" onClick={() => picker.current?.click()}>+</button>
              <input ref={picker} type="file" multiple hidden accept={chat.supportsDocuments ? undefined : 'image/*'} onChange={(event) => {
                const files = [...event.target.files ?? []];
                event.target.value = '';
                if (files.length > 0) void attach(files);
              }} />
            </>
          ) : null}
          {draft || expanded ? <button type="button" aria-expanded={expanded} onClick={() => { setExpanded(!expanded); field.current?.focus(); }}>{expanded ? 'Smaller' : 'Larger'}</button> : null}
          <span className="spacer" />
          {canStop ? <button type="button" disabled={stopping} title="Stop turn (Esc)" onClick={() => void stop()}>Stop</button> : null}
          {hasQueue && chat.turnState !== 'idle'
            ? <button type="button" disabled={!canQueue} title="Send when this turn finishes (Option-Return)" onClick={() => void send('queue')}>Queue</button> : null}
          <button type="submit" data-primary disabled={!canSend}>{active ? 'Send now' : 'Send'}</button>
        </div>
      </form>
    </>
  );
}
