import { postToHost } from '../host';

/** A file the host lets browsers open. `id` is the only name the host accepts for it. */
export interface PreviewFile {
  id: string;
  filename: string;
  byteCount: number;
  paneSessionName?: string;
  /** Files an agent shared together. */
  previewGroupID?: string;
  /** Seconds since 2001-01-01, as Swift encodes dates. */
  createdAt?: number;
  /** Raised when the host replaces the file's content. */
  contentRevision?: number;
}
export interface PreviewCollection { id: string; title: string; files: PreviewFile[] }

export async function listPreviews(worktreeID: string): Promise<PreviewFile[]> {
  return (await (await postToHost('/host/previews', { worktreeID })).json()) as PreviewFile[];
}

export async function readPreview(worktreeID: string, id: string): Promise<Uint8Array<ArrayBuffer>> {
  return new Uint8Array(await (await postToHost('/host/previews/read', { worktreeID, id })).arrayBuffer());
}

/** What an agent shared together opens together, newest first. */
export function collectionsOf(files: PreviewFile[]): PreviewCollection[] {
  const groups = new Map<string, PreviewFile[]>();
  for (const file of files) {
    const id = file.previewGroupID ?? file.id;
    groups.set(id, [...(groups.get(id) ?? []), file]);
  }
  return [...groups].map(([id, members]) => ({
    id, files: members, title: members[0].filename + (members.length > 1 ? ` + ${members.length - 1} more` : ''),
  })).reverse().sort((a, b) => (b.files[0].createdAt ?? 0) - (a.files[0].createdAt ?? 0));
}

export type PreviewContent =
  | { kind: 'html' | 'markdown' | 'text'; text: string }
  | { kind: 'image'; url: string }
  | { kind: 'none' };

const IMAGES: Record<string, string> = {
  png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', avif: 'image/avif',
  bmp: 'image/bmp', ico: 'image/x-icon', svg: 'image/svg+xml',
};
const MARKDOWN = ['md', 'markdown', 'mdown', 'mkd', 'mkdn'];

export async function contentOf(filename: string, bytes: Uint8Array<ArrayBuffer>): Promise<PreviewContent> {
  const extension = /\.([^.]+)$/.exec(filename)?.[1].toLowerCase() ?? '';
  // An SVG in an <img> cannot run scripts or load anything.
  if (Object.hasOwn(IMAGES, extension)) return { kind: 'image', url: await dataURL(new Blob([bytes], { type: IMAGES[extension] })) };
  if (extension === 'html' || extension === 'htm') return { kind: 'html', text: new TextDecoder().decode(bytes) };
  if (bytes.includes(0)) return { kind: 'none' };
  try {
    const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    return { kind: MARKDOWN.includes(extension) ? 'markdown' : 'text', text };
  } catch {
    return { kind: 'none' };
  }
}

function dataURL(blob: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

/** Saves a file. A blob URL has the web client's origin, so its type must be one that no browser renders. */
export function download(filename: string, bytes: Uint8Array<ArrayBuffer>) {
  const url = URL.createObjectURL(new Blob([bytes], { type: 'application/octet-stream' }));
  const link = document.createElement('a');
  link.href = url;
  link.download = filename;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}
