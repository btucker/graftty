import { useEffect, useRef, useState } from 'react';
import { attachmentsProblem, draftDocument, pngImage } from './attachments';
import { followTerminal, type useDraft } from './drafts';
import { slashMatches, type ChatCommand, type ChatSnapshot, type QueuedMessage } from './transcript';
import type { AgentChat } from './useAgentChat';

const MAX_SHOWN = 60;

export function Composer({ chat, name, live, composer, sendsMidTurn, actions, report, onSend }: {
  chat: ChatSnapshot; name: string; live: boolean; composer: ReturnType<typeof useDraft>; sendsMidTurn: boolean;
  actions: AgentChat; report: (outcome: Promise<string | null>) => Promise<boolean>; onSend: () => void;
}) {
  const [{ text: draft, images, documents, problem, terminalBase }, change] = composer;
  const setDraft = (text: string) => change(() => ({ text }));
  const [sending, setSending] = useState(false);
  const [stopping, setStopping] = useState(false);
  const [editing, setEditing] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const [highlighted, setHighlighted] = useState(0);
  const [dismissed, setDismissed] = useState<string | null>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);

  const queue = chat.queuedMessages;
  const hasQueue = queue !== undefined;
  const active = chat.turnState === 'active';
  const isEmpty = draft.trim() === '' && images.length + documents.length === 0;
  const ready = live && !sending && !isEmpty;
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
  useEffect(() => { setHighlighted(0); }, [draft]);
  useEffect(() => {
    const element = field.current;
    if (!element) return;
    element.style.height = 'auto';
    element.style.height = expanded ? '' : `${Math.min(element.scrollHeight, 200)}px`;
  }, [draft, expanded]);

  const send = async (mode: 'steer' | 'queue') => {
    if (mode === 'queue' ? !canQueue : !canSend) return;
    // A refused message comes back beside whatever was attached since.
    const tooMuch = attachmentsProblem(images, documents);
    if (tooMuch) { change(() => ({ problem: tooMuch })); return; }
    setSending(true);
    setExpanded(false);
    onSend();
    // Empty the field now: a slow terminal can take seconds, and the next message may already be on its way.
    change(() => ({ text: '', images: [], documents: [], problem: null }));
    const failure = await actions.submit(draft, {
      ...(hasQueue ? { mode } : {}),
      ...(terminalBase === undefined ? {} : { expectedDraft: terminalBase }),
      ...(images.length > 0 ? { images: images.map((image) => image.data) } : {}),
      ...(documents.length > 0 ? { documents: documents.map(({ name, data }) => ({ name, data })) } : {}),
    });
    setSending(false);
    if (failure === null) return;
    change((now) => ({
      text: [draft, now.text].filter(Boolean).join('\n\n'), images: [...images, ...now.images], documents: [...documents, ...now.documents], problem: failure,
    }));
  };
  const attach = async (files: File[]) => {
    const pictures = files.filter((file) => file.type.startsWith('image/') && chat.supportsImages);
    const others = files.filter((file) => !pictures.includes(file) && chat.supportsDocuments);
    const added = await Promise.all([Promise.all(pictures.map(pngImage)), Promise.all(others.map(draftDocument))]).catch(() => null);
    change((now) => {
      if (!added) return { problem: 'That file could not be read.' };
      if (pictures.length + others.length < files.length) return { problem: 'This agent cannot take that kind of file.' };
      const all = { images: [...now.images, ...added[0]], documents: [...now.documents, ...added[1]] };
      const tooMuch = attachmentsProblem(all.images, all.documents);
      return tooMuch ? { problem: tooMuch } : { ...all, problem: null };
    });
  };
  const choose = (command: ChatCommand) => { setDraft(`${command.invocation} `); setBrowsing(false); field.current?.focus(); };
  const stop = async () => { setStopping(true); await report(actions.interrupt()); setStopping(false); };
  const edit = async (message: QueuedMessage) => {
    setEditing(true);
    // Keep what was typed while the host took the message back.
    if (await report(actions.cancelQueued(message.submissionID))) {
      change((now) => ({ text: [message.text, now.text].filter(Boolean).join('\n\n') }));
      field.current?.focus();
    }
    setEditing(false);
  };

  /** Returns whether the key did something here instead of in the field. */
  const handleKey = (key: string, { alt, shift }: { alt: boolean; shift: boolean }): boolean => {
    if (key === 'Enter' && alt && !shift) { void send(canQueue ? 'queue' : 'steer'); return true; }
    if (chosen) {
      if (key === 'ArrowDown') { setHighlighted(Math.min(highlighted + 1, matches.length - 1)); return true; }
      if (key === 'ArrowUp') { setHighlighted(Math.max(highlighted - 1, 0)); return true; }
      if (key === 'Tab' || (key === 'Enter' && !shift)) { choose(chosen); return true; }
      if (key === 'Escape') { setDismissed(draft); return true; }
      return false;
    }
    if (key === 'Enter' && !shift) { void send('steer'); return true; }
    const last = queue?.at(-1);
    if (key === 'ArrowUp' && draft === '' && isEmpty && last && !editing) { void edit(last); return true; }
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
              <button type="button" onClick={() => void report(actions.promoteQueued(message.submissionID))}>Send now</button>
              <button type="button" disabled={editing} onClick={() => void edit(message)}>Edit</button>
              <button type="button" onClick={() => void report(actions.cancelQueued(message.submissionID))}>Remove</button>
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
          <div className="composer-commands" role="listbox" aria-label="Commands">
            {(browsing ? chat.commands : matches).map((command) => (
              <button key={command.name} type="button" role="option" aria-selected={command === chosen} onClick={() => choose(command)}
                      ref={(element) => { if (command === chosen) element?.scrollIntoView?.({ block: 'nearest' }); }}>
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
        {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
        {diverged ? (
          <div className="chat-note chat-terminal-draft" role="status">
            {terminalDraft === '' ? 'The terminal draft changed.' : (
              <>
                <span>The terminal holds “{terminalDraft.length > MAX_SHOWN ? `${terminalDraft.slice(0, MAX_SHOWN)}…` : terminalDraft}”.</span>
                <button type="button" onClick={() => change(() => ({ text: terminalDraft, terminalBase: terminalDraft, problem: null }))}>Edit it here</button>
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
