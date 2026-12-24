export interface DraftImage { url: string; data: string; size: number }
export interface DraftDocument { name: string; data: string; size: number }

// The host drops a message that breaks these: `WorktreePromptFile.validationError`.
const MAX_COUNT = 8;
const MAX_IMAGE_BYTES = 2.5 * 1024 * 1024;
const MAX_TOTAL_BYTES = 4 * 1024 * 1024;
/** The longest side the Mac app sends, inside the host's 4096. */
const MAX_SIDE = 3072;

/** Redraws a picture as a PNG, the only format the host takes. */
export async function pngImage(file: File): Promise<DraftImage> {
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, MAX_SIDE / Math.max(bitmap.width, bitmap.height));
  const canvas = document.createElement('canvas');
  canvas.width = Math.max(1, Math.round(bitmap.width * scale));
  canvas.height = Math.max(1, Math.round(bitmap.height * scale));
  canvas.getContext('2d')!.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
  bitmap.close();
  const url = canvas.toDataURL('image/png');
  const data = url.slice(url.indexOf(',') + 1);
  if (!data) throw new Error('The browser could not redraw this image');
  return { url, data, size: Math.ceil(data.length * 3 / 4) };
}

const MAX_NAME_BYTES = 255;
const bytesIn = (text: string) => new TextEncoder().encode(text).length;

/** A longer name makes the host close the connection. The extension stays, because it tells the agent what the file is. */
function hostName(name: string): string {
  const safe = name.replace(/[/\\:\p{Cc}]/gu, '-');
  const extension = /\.[^.]{1,16}$/.exec(safe)?.[0] ?? '';
  const stem = [...safe.slice(0, safe.length - extension.length)];
  while (stem.length > 0 && bytesIn(stem.join('') + extension) > MAX_NAME_BYTES) stem.pop();
  return stem.join('') + extension;
}

/** Any other file goes as it is, under a name the host accepts. */
export async function draftDocument(file: File): Promise<DraftDocument> {
  // `attachmentsProblem` refuses this one for its size, so do not read gigabytes first.
  if (file.size > MAX_TOTAL_BYTES) return { name: hostName(file.name), data: '', size: file.size };
  const url = await new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
  return { name: hostName(file.name), data: url.slice(url.indexOf(',') + 1), size: file.size };
}

const total = (files: { size: number }[]) => files.reduce((sum, file) => sum + file.size, 0);

export function attachmentsProblem(images: DraftImage[], documents: DraftDocument[]): string | null {
  if (images.length + documents.length > MAX_COUNT) return `Attach up to ${MAX_COUNT} ${documents.length > 0 ? 'files' : 'images'}.`;
  if (total(images) > MAX_IMAGE_BYTES) return 'Images must total 2.5 MB or less.';
  if (documents.some(({ size }) => size === 0)) return 'That file is empty.';
  if (total(images) + total(documents) > MAX_TOTAL_BYTES) return 'Attachments must total 4 MB or less.';
  return null;
}
