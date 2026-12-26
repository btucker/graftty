import type { ILink, Terminal } from 'ghostty-web';

export type IBuffer = Terminal['buffer']['active'];

/** ghostty-web's own pattern (`UrlRegexProvider`), so a link on one row reads as it did before. */
const URL_PATTERN = /(?:https?:\/\/|mailto:|ftp:\/\/|ssh:\/\/|git:\/\/|tel:|magnet:|gemini:\/\/|gopher:\/\/|news:)[\w\-.~:/?#@!$&*+,;=%]+/gi;
const TRAILING_PUNCTUATION = /[.,;!?)\]]+$/;
/** Longer than any real URL, and short enough to scan on every pointer move. */
const MAX_ROWS = 40;

export interface TerminalLink { text: string; range: ILink['range'] }

/** One character per cell, so that an index in the text is a column. */
function rowText(buffer: IBuffer, y: number): string {
  const line = buffer.getLine(y);
  if (!line) return '';
  let text = '';
  for (let x = 0; x < line.length; x++) {
    const code = line.getCell(x)?.getCodepoint() ?? 0;
    text += code < 32 || code > 0xffff ? ' ' : String.fromCharCode(code);
  }
  return text;
}

/** Whether row `y` continues the row above. The library does not say for rows in scrollback, so there a full row decides. */
function continues(buffer: IBuffer, y: number, scrollback: number): boolean {
  if (y <= 0 || y >= buffer.length) return false;
  if (y >= scrollback) return buffer.getLine(y)?.isWrapped ?? false;
  return /\S$/.test(rowText(buffer, y - 1)) && /^\S/.test(rowText(buffer, y));
}

/** Links on the line that row `y` is part of, joined across the rows it wraps over. */
export function linksThrough(buffer: IBuffer, y: number, scrollback: number): TerminalLink[] {
  let first = y;
  while (y - first < MAX_ROWS && continues(buffer, first, scrollback)) first--;
  let last = y;
  while (last - y < MAX_ROWS && continues(buffer, last + 1, scrollback)) last++;
  let text = '';
  for (let row = first; row <= last; row++) text += rowText(buffer, row);
  const cols = buffer.getLine(y)?.length ?? 0;
  if (cols === 0) return [];
  const cell = (index: number) => ({ x: index % cols, y: first + Math.floor(index / cols) });
  return [...text.matchAll(URL_PATTERN)].flatMap((match) => {
    const url = match[0].replace(TRAILING_PUNCTUATION, '');
    return url.length > 8 ? [{ text: url, range: { start: cell(match.index), end: cell(match.index + url.length - 1) } }] : [];
  });
}

const scrollbackOf = (term: Terminal) => (term.buffer.active.type === 'normal' ? term.getScrollbackLength() : 0);

export const openLink = (url: string) => { window.open(url, '_blank', 'noopener,noreferrer'); };

/** Replaces the library's detectors, which read one row at a time and would claim the first part of a wrapped URL. */
export function installLinks(term: Terminal): void {
  const detector = (term as unknown as { linkDetector?: { providers: unknown[] } }).linkDetector;
  if (detector) detector.providers = [];
  term.registerLinkProvider({
    provideLinks: (y, callback) => callback(linksThrough(term.buffer.active, y, scrollbackOf(term)).map((link) => ({
      ...link,
      activate: (event: MouseEvent) => { if (event.ctrlKey || event.metaKey) openLink(link.text); },
    }))),
  });
}

/** The link under a point on the screen. */
export function linkAtPoint(term: Terminal, canvas: DOMRect, clientX: number, clientY: number): string | null {
  const metrics = term.renderer?.getMetrics();
  if (!metrics) return null;
  const x = Math.floor((clientX - canvas.left) / metrics.width);
  const row = Math.floor((clientY - canvas.top) / metrics.height);
  if (!(x >= 0 && x < term.cols && row >= 0 && row < term.rows)) return null;
  const scrollback = scrollbackOf(term);
  const y = scrollback - Math.floor(term.viewportY) + row;
  return linksThrough(term.buffer.active, y, scrollback).find(({ range: { start, end } }) =>
    (y > start.y || (y === start.y && x >= start.x)) && (y < end.y || (y === end.y && x <= end.x)))?.text ?? null;
}
