import { useEffect, useState } from 'react';
import { createPortal } from 'react-dom';
import { PreviewViewer } from './PreviewViewer';
import type { PreviewFile } from './previews';
import { usePreviews } from './usePreviews';
import './preview.css';

export interface QuestionDocument {
  question: string;
  files: string[];
  previewID?: string;
  /** Without a `previewID`, show the newest shared file with the first name. */
  newest?: boolean;
}

const basename = (path: string) => path.slice(path.lastIndexOf('/') + 1);

/** Opens what an agent wants read before the person answers. `host` is the other Mac that has the files, if one does. */
export function QuestionFiles({ worktreeID, host, document }: { worktreeID: string; host: string | null; document: QuestionDocument }) {
  /** Which named file was chosen, or -1 for a document the question does not name. */
  const [open, setOpen] = useState<number | null>(null);
  if (document.files.length === 0 && !document.previewID) return null;
  // The host reads only its own Mac's shared files.
  if (host !== null) return <p className="preview-note">Open {document.files.map(basename).join(', ') || 'the document'} on {host}.</p>;
  return (
    <div className="question-files">
      {document.files.map((path, index) => (
        <button key={path} type="button" className="button" title={path} onClick={() => setOpen(index)}>{basename(path)}</button>
      ))}
      {document.files.length === 0 ? <button type="button" className="button" onClick={() => setOpen(-1)}>Read more</button> : null}
      {open !== null
        ? <DocumentDialog worktreeID={worktreeID} document={document} chosen={open} onClose={() => setOpen(null)} /> : null}
    </div>
  );
}

export function DocumentDialog({ worktreeID, document: shown, chosen, onClose }: {
  worktreeID: string; document: QuestionDocument; chosen: number; onClose: () => void;
}) {
  const { collections, problem } = usePreviews(worktreeID);
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') { event.stopPropagation(); onClose(); } };
    // Capture, so a focused terminal does not receive the key.
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [onClose]);
  // The host links one collection to a question. It leaves out a file it could not read.
  const linked = collections?.find(({ id, files }) => (shown.newest
    ? files.some(({ filename }) => filename.toLowerCase() === basename(shown.files[0]).toLowerCase()) : id === shown.previewID));
  const { positions, missing } = matchFiles(shown.files, linked?.files ?? []);
  const unavailable = missing.length > 0 ? `Not available: ${missing.join(', ')}` : linked ? null : 'This document is no longer available.';
  return createPortal(
    <div className="dialog-backdrop" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <section className="preview-dialog" role="dialog" aria-modal="true" aria-label={shown.question}>
        <header>
          <p>{shown.question}</p>
          <button type="button" className="icon-button" autoFocus aria-label="Close" onClick={onClose}>×</button>
        </header>
        {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
        {collections && unavailable ? <p className="preview-note" role="status">{unavailable}</p> : null}
        {linked ? <PreviewViewer key={linked.id} worktreeID={worktreeID} collection={linked} initial={positions[chosen] ?? 0} />
          : collections ? null : problem ? null : <p className="preview-note">Loading…</p>}
      </section>
    </div>, document.body);
}

/** Pairs each named path with a shared file. Files from different folders can share a name, so each pairs once. */
function matchFiles(paths: string[], files: PreviewFile[]) {
  const free = files.map(({ filename }) => filename.toLowerCase());
  const missing: string[] = [];
  const positions = paths.map((path) => {
    const position = free.indexOf(basename(path).toLowerCase());
    if (position < 0) { missing.push(basename(path)); return undefined; }
    free[position] = '';
    return position;
  });
  return { positions, missing };
}
