import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { DocumentDialog } from '../preview/QuestionFiles';
import '../preview/preview.css';
import { currentStep, isDiff, liveLabel, messageContent, parseDiff, progressOf, rowsOf, stepLabel, type ActivityRow, type Diff, type FileDiff, type PreviewFileName, type Row, type StepStatus } from './activity';
import { CopyButton } from './CopyButton';
import { promptParts, visibleItems, type Notice } from './prompt';
import { Reply } from './Reply';
import type { ChatItem, ChatSnapshot } from './transcript';

/** `jump` changes when the person sends a message, which brings the end back into view. */
export function Conversation({ chat, name, worktreePath, canPreview, jump }: {
  chat: ChatSnapshot; name: string; worktreePath: string; canPreview: boolean; jump: number;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const following = useRef(true);
  const position = useRef(0);
  const [away, setAway] = useState(false);
  const [preview, setPreview] = useState<PreviewFileName | null>(null);
  const previous = useRef<Row[]>([]);
  const rows = useMemo(() => rowsOf(visibleItems(chat.items), worktreePath, previous.current), [chat.items, worktreePath]);
  useEffect(() => { previous.current = rows; }, [rows]);
  const toEnd = () => {
    following.current = true;
    setAway(false);
    if (scroller.current) scroller.current.scrollTop = scroller.current.scrollHeight;
  };
  useLayoutEffect(() => { if (following.current) toEnd(); }, [chat.items]);
  useLayoutEffect(toEnd, [jump]);
  // A request card or a longer draft takes space from below, and the line that names the running step adds some above.
  useEffect(() => {
    const element = scroller.current;
    if (!element || !content.current) return;
    const observer = new ResizeObserver(() => { if (following.current) element.scrollTop = element.scrollHeight; });
    observer.observe(element);
    observer.observe(content.current);
    return () => observer.disconnect();
  }, []);
  const last = rows.at(-1);
  const working = chat.turnState === 'active' && !chat.endedReason;
  return (
    <div className="chat-body">
      <div className="chat-scroll" ref={scroller} onScroll={(event) => {
        const { scrollHeight, scrollTop, clientHeight } = event.currentTarget;
        // Only moving up leaves the end: the page also gets longer, or its window shorter, without anyone scrolling.
        following.current = scrollHeight - scrollTop - clientHeight < 40 || (following.current && scrollTop >= position.current);
        position.current = scrollTop;
        setAway(!following.current);
      }}>
        <div ref={content}>
          {chat.items.length === 0 ? <div className="chat-empty">Send {name} a message to begin.</div> : null}
          {rows.map((row) => {
            if (!row.isActivity) return <Message key={row.id} item={row.items[0]} />;
            const { headline, statuses } = progressOf(row, chat);
            return <Activity key={row.id} row={row} headline={headline} statuses={statuses.join(' ')} isRunning={row === last && currentStep(row, chat) !== null}
                             onPreview={canPreview ? setPreview : undefined} />;
          })}
          {working ? <div className="chat-working" role="status"><span className="chat-dots" aria-hidden="true"><i /><i /><i /></span>{liveLabel(last, chat)}</div> : null}
        </div>
      </div>
      {away ? <button type="button" className="chat-latest" onClick={toEnd}>↓ Latest</button> : null}
      {preview ? <DocumentDialog worktreeID={worktreePath} document={{ question: preview.displayPath, files: [preview.filename], newest: true }}
                                 chosen={0} onClose={() => setPreview(null)} /> : null}
    </div>
  );
}

// Memoized because streaming renders the list for every few characters.
const Message = memo(function Message({ item }: { item: ChatItem }) {
  switch (item.kind) {
    case 'user': return promptParts(item.text).map(({ from, notice, text }, index) => (notice
      ? <NoticeLine key={index} notice={notice} text={text} />
      : from === undefined
      ? <UserMessage key={index} message={text} />
      : <details key={index} className="chat-peer"><summary>{from} sent a note</summary><p>{text}</p></details>));
    case 'agent': return <Reply text={item.text} isComplete={item.isComplete} />;
    default: return <div className="chat-note chat-notice">{item.text}</div>;
  }
});

function noticeIcon({ kind, status }: Notice): string {
  if (kind !== 'task') return kind === 'forge' ? '⑂' : '▣';
  return status === 'completed' ? '✓' : status === 'failed' ? '!' : '◷';
}

function NoticeLine({ notice, text }: { notice: Notice; text: string }) {
  const line = (
    <>
      <span className="chat-notice-icon" aria-hidden="true">{noticeIcon(notice)}</span>
      <b className="chat-source">{notice.source}</b> · <span className="chat-headline">{text}</span>
    </>
  );
  return notice.detail === undefined
    ? <div className="chat-automated">{line}</div>
    : <details className="chat-automated"><summary>{line}</summary><p>{notice.detail}</p></details>;
}

const SHOWN_LINES = 9;

function UserMessage({ message }: { message: string }) {
  const { text, attachments } = useMemo(() => messageContent(message), [message]);
  const [expanded, setExpanded] = useState(false);
  const [isLong, setIsLong] = useState(false);
  const words = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const element = words.current;
    if (!element || expanded) return;
    const measure = () => setIsLong(element.scrollHeight > element.clientHeight + 1 || text.split('\n').length > SHOWN_LINES);
    measure();
    // A narrower pane wraps the same words over more lines.
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [text, expanded]);
  return (
    <>
      {attachments.length > 0
        ? <div className="chat-attachments">{attachments.map((label, index) => <span key={index}>{label}</span>)}</div> : null}
      {text ? (
        <div className="chat-user">
          <div ref={words} className="chat-words" data-expanded={expanded}>{text}</div>
          {isLong ? <button type="button" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>{expanded ? 'Show less' : 'Show more'}</button> : null}
        </div>
      ) : null}
    </>
  );
}

// `statuses` holds one word for each step, so that an unchanged row still compares equal.
const Activity = memo(function Activity({ row, headline, statuses, isRunning, onPreview }: {
  row: ActivityRow; headline: string; statuses: string; isRunning: boolean; onPreview?: (file: PreviewFileName) => void;
}) {
  const [open, setOpen] = useState(false);
  const statusOf = statuses.split(' ') as StepStatus[];
  return (
    <div className="chat-activity">
      <button type="button" className="chat-summary" aria-expanded={open} data-running={isRunning} onClick={() => setOpen(!open)}>
        {headline}
      </button>
      {row.diffs.map((file) => <DiffCard key={file.id} file={file} />)}
      {row.previews.map((file) => <PreviewCard key={file.id} file={file} onOpen={onPreview} />)}
      {open ? (
        <div className="chat-steps">
          {row.steps.map((step, index) => <Step key={step.id} step={step} status={statusOf[index]} original={row.items.find(({ id }) => id === step.id)?.text ?? step.text} />)}
        </div>
      ) : null}
    </div>
  );
});

function PreviewCard({ file, onOpen }: { file: PreviewFileName; onOpen?: (file: PreviewFileName) => void }) {
  const content = <><strong>{file.filename}</strong><small>{file.displayPath}</small></>;
  return onOpen
    ? <button type="button" className="chat-preview" aria-label={`Preview ${file.filename}`} onClick={() => onOpen(file)}>{content}</button>
    : <div className="chat-preview">{content}</div>;
}

function DiffCard({ file }: { file: FileDiff }) {
  const [open, setOpen] = useState(false);
  const { additions, deletions } = file.diff;
  return (
    <div className="chat-diff">
      <button type="button" aria-expanded={open} aria-label={`${file.title}, ${additions} added, ${deletions} removed`} onClick={() => setOpen(!open)}>
        <span>{file.title}</span>
        {additions > 0 ? <ins>+{additions}</ins> : null}
        {deletions > 0 ? <del>-{deletions}</del> : null}
      </button>
      {open ? <DiffLines diff={file.diff} raw={file.raw} /> : null}
    </div>
  );
}

const SHOWN_DIFF_LINES = 24;

function DiffLines({ diff, raw }: { diff: Diff; raw: string }) {
  const [full, setFull] = useState(false);
  const lines = full ? diff.lines : diff.lines.slice(0, SHOWN_DIFF_LINES);
  return (
    <>
      <pre className="chat-diff-lines"><code>{lines.map(({ kind, text }, index) => <span key={index} data-kind={kind}>{text || ' '}</span>)}</code></pre>
      <div className="chat-tools">
        <CopyButton text={() => raw} />
        {diff.lines.length > SHOWN_DIFF_LINES
          ? <button type="button" onClick={() => setFull(!full)}>{full ? 'Show less' : `Full diff (${diff.lines.length} lines)`}</button> : null}
      </div>
    </>
  );
}

const SHOWN_OUTPUT_LINES = 8;

/** One step: the start of it in a row, and all of it with its output once opened. */
function Step({ step, status, original }: { step: ChatItem; status: StepStatus; original: string }) {
  const [open, setOpen] = useState(false);
  const diff = useMemo(() => (step.kind === 'fileChange' && step.detail ? parseDiff(step.detail) : null), [step]);
  return (
    <div className="chat-step">
      <button type="button" aria-expanded={open} aria-label={status === 'done' ? undefined : stepLabel(step, status)} data-kind={step.kind} title={original} onClick={() => setOpen(!open)}>{step.text}</button>
      {open ? (
        <div>
          <p>{original}</p>
          {diff && isDiff(diff) ? <DiffLines diff={diff} raw={step.detail!} /> : step.detail ? <Output text={step.detail} /> : null}
        </div>
      ) : null}
    </div>
  );
}

function Output({ text }: { text: string }) {
  const [full, setFull] = useState(false);
  const lines = text.split('\n');
  return (
    <>
      <pre>{full ? text : lines.slice(-SHOWN_OUTPUT_LINES).join('\n')}</pre>
      <div className="chat-tools">
        <CopyButton text={() => text} />
        {lines.length > SHOWN_OUTPUT_LINES
          ? <button type="button" onClick={() => setFull(!full)}>{full ? 'Show less' : `Full output (${lines.length} lines)`}</button> : null}
      </div>
    </>
  );
}
