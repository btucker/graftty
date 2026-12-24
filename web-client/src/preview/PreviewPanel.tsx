import { useState } from 'react';
import { PreviewViewer } from './PreviewViewer';
import { usePreviews } from './usePreviews';
import './preview.css';

/** The worktree's shared files, beside its agents. */
export function PreviewPanel({ worktreeID }: { worktreeID: string }) {
  const { collections, problem } = usePreviews(worktreeID);
  const [picked, setPicked] = useState<string | null>(null);
  const shown = collections?.find(({ id }) => id === picked) ?? collections?.[0];
  return (
    <aside className="preview-panel" aria-label="Files">
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      {collections?.length === 0 ? <p className="preview-note">No agent has shared a file here yet.</p> : null}
      {collections && shown ? (
        <>
          <select aria-label="Shared files" value={shown.id} onChange={(event) => setPicked(event.target.value)}>
            {collections.map(({ id, title, files }) => <option key={id} value={id}>{title}{sharedAt(files[0].createdAt)}</option>)}
          </select>
          <PreviewViewer key={shown.id} worktreeID={worktreeID} collection={shown} />
        </>
      ) : null}
    </aside>
  );
}

function sharedAt(createdAt: number | undefined): string {
  if (createdAt === undefined) return '';
  // Swift reference dates count from 2001-01-01.
  return ` · ${new Date((createdAt + 978_307_200) * 1000).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })}`;
}
