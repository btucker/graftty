import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import Markdown, { defaultUrlTransform, type Components } from 'react-markdown';
import remarkGfm from 'remark-gfm';
import { keepKeyboard } from './keepKeyboard';
import { contentOf, download, readPreview, type PreviewCollection, type PreviewContent, type PreviewFile } from './previews';

/** Longer text would stall the page. The download is always complete. */
const MAX_TEXT = 512 * 1024;
/** Formatting takes seconds beyond this, and it blocks the terminals too. */
const MAX_MARKDOWN = 256 * 1024;
const RETRY_MS = 3000;

/** One collection: its files as tabs, and the selected file. */
export function PreviewViewer({ worktreeID, collection, initial = 0 }: {
  worktreeID: string; collection: PreviewCollection; initial?: number;
}) {
  const [index, setIndex] = useState(initial);
  const file = collection.files[index] ?? collection.files[0];
  return (
    <div className="preview">
      {collection.files.length > 1 ? (
        <div className="tabs" role="tablist">
          {collection.files.map((entry, position) => (
            <button key={entry.id} type="button" role="tab" aria-selected={entry === file} onClick={() => setIndex(position)}>{entry.filename}</button>
          ))}
        </div>
      ) : null}
      <FileView key={file.id} worktreeID={worktreeID} file={file} />
    </div>
  );
}

function FileView({ worktreeID, file }: { worktreeID: string; file: PreviewFile }) {
  const { id, filename, contentRevision = 0 } = file;
  // The previous revision stays on screen until the next one arrives.
  const [loaded, setLoaded] = useState<{ revision: number; bytes: Uint8Array<ArrayBuffer>; content: PreviewContent } | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  useEffect(() => {
    let cancelled = false;
    let retry: ReturnType<typeof setTimeout> | undefined;
    const load = async () => {
      try {
        const bytes = await readPreview(worktreeID, id);
        const content = await contentOf(filename, bytes);
        if (cancelled) return;
        setLoaded({ revision: contentRevision, bytes, content });
        setProblem(null);
      } catch (error) {
        if (cancelled) return;
        setProblem(error instanceof Error ? error.message : String(error));
        retry = setTimeout(() => void load(), RETRY_MS);
      }
    };
    void load();
    return () => { cancelled = true; clearTimeout(retry); };
  }, [worktreeID, id, filename, contentRevision]);
  return (
    <>
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      {loaded ? (
        <>
          <div className="preview-content"><Content key={loaded.revision} filename={filename} content={loaded.content} /></div>
          <div className="button-row"><button type="button" onClick={() => download(filename, loaded.bytes)}>Download</button></div>
        </>
      ) : problem ? null : <p className="preview-note">Loading {filename}…</p>}
    </>
  );
}

function Content({ filename, content }: { filename: string; content: PreviewContent }) {
  switch (content.kind) {
    case 'html': return <HTMLFrame title={filename} html={content.text} />;
    case 'markdown': return content.text.length > MAX_MARKDOWN ? <PlainText text={content.text} /> : (
      <div className="chat-agent preview-markdown">
        <Markdown remarkPlugins={PLUGINS} components={COMPONENTS} urlTransform={markdownURL}>{content.text}</Markdown>
      </div>
    );
    case 'image': return <img src={content.url} alt={filename} />;
    case 'text': return <PlainText text={content.text} />;
    case 'none': return <p className="preview-note">This file has no preview. Download it to open it.</p>;
  }
}

function PlainText({ text }: { text: string }) {
  return (
    <>
      <pre>{text.slice(0, MAX_TEXT)}</pre>
      {text.length > MAX_TEXT ? <p className="preview-note">Only the beginning is shown. Download the file to read the rest.</p> : null}
    </>
  );
}

/**
 * Agent-made HTML runs in the host's sealed page (`WebPreviewFrame`), which has no
 * origin and no HTTP access. The sandbox attribute repeats that limit in case a proxy drops
 * the page's headers. An inline `srcdoc` would inherit this page's policy instead.
 */
function HTMLFrame({ title, html }: { title: string; html: string }) {
  const sent = useRef(false);
  const frame = useRef<HTMLIFrameElement>(null);
  const [stopped, setStopped] = useState(false);
  useLayoutEffect(() => (frame.current ? keepKeyboard(frame.current, () => setStopped(true)) : undefined), [stopped]);
  if (stopped) return <p className="preview-note">This file kept taking the keyboard, so its preview was stopped. Download it to open it.</p>;
  return (
    <iframe ref={frame} title={title} src="/preview-frame" sandbox="allow-scripts" referrerPolicy="no-referrer" onLoad={(event) => {
      // Writing the document into the frame fires `load` again.
      if (sent.current) return;
      sent.current = true;
      // A sandboxed frame has no origin to name as the target.
      event.currentTarget.contentWindow?.postMessage(html, '*');
    }} />
  );
}

const PLUGINS = [remarkGfm];
const COMPONENTS: Components = {
  a: ({ href, children }) => (/^https?:\/\//i.test(href ?? '')
    ? <a href={href} target="_blank" rel="noreferrer">{children}</a> : <>{children}</>),
  img: ({ src, alt }) => (src ? <img src={src} alt={alt} /> : <>{alt}</>),
};
/** A preview must not make the browser request anything, so an image has to be embedded. */
const markdownURL = (url: string, key: string) =>
  (key === 'src' ? (/^data:image\//i.test(url) ? url : '') : defaultUrlTransform(url));
