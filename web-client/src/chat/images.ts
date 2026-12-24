export interface DraftImage { url: string; data: string; size: number }

// The host drops a message that breaks these: `WorktreePromptImageSet.validationError`.
const MAX_COUNT = 8;
const MAX_TOTAL_BYTES = 2.5 * 1024 * 1024;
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

export function imagesProblem(images: DraftImage[]): string | null {
  if (images.length > MAX_COUNT) return `Attach up to ${MAX_COUNT} images.`;
  if (images.reduce((total, image) => total + image.size, 0) > MAX_TOTAL_BYTES) return 'Images must total 2.5 MB or less.';
  return null;
}
