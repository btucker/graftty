import { describe, expect, test } from 'vitest';
import { linksThrough, type IBuffer } from './terminalLinks';

/** `>` marks a row that continues the one above. */
function screen(cols: number, ...rows: string[]): IBuffer {
  const lines = rows.map((row) => ({ isWrapped: row.startsWith('>'), text: row.replace(/^>/, '').padEnd(cols) }));
  return {
    length: lines.length,
    getLine: (y: number) => lines[y] && {
      length: cols, isWrapped: lines[y].isWrapped,
      getCell: (x: number) => ({ getCodepoint: () => (lines[y].text[x] === ' ' ? 0 : lines[y].text.charCodeAt(x)) }),
    },
  } as unknown as IBuffer;
}
const texts = (buffer: IBuffer, y: number, scrollback = 0) => linksThrough(buffer, y, scrollback).map((link) => link.text);

// @spec WEB-14.7: When a URL in a web terminal wraps over several rows, the application shall treat every row of it as one link to the whole URL, on the screen and in scrollback.
describe('terminal links', () => {
  const rows = ['see https://example', '>.com/a/long/path?q=', '>1. Then more text', 'https://next.test/x'];

  test('join a wrapped URL from any of its rows', () => {
    const buffer = screen(19, ...rows);
    for (const y of [0, 1, 2]) expect(texts(buffer, y)).toEqual(['https://example.com/a/long/path?q=1']);
    expect(linksThrough(buffer, 1, 0)[0].range).toEqual({ start: { x: 4, y: 0 }, end: { x: 0, y: 2 } });
    expect(texts(buffer, 3)).toEqual(['https://next.test/x']);
  });

  test('join a wrapped URL in scrollback, where rows carry no wrap mark', () => {
    const plain = rows.map((row) => row.replace('>', ''));
    const buffer = screen(19, plain[0], plain[1], `>${plain[2]}`, 'end');
    for (const y of [0, 1, 2]) expect(texts(buffer, y, 2)).toEqual(['https://example.com/a/long/path?q=1']);
  });

  test('do not join separate lines', () => {
    expect(texts(screen(19, 'https://one.test/ab', 'next'), 0)).toEqual(['https://one.test/ab']);
    expect(texts(screen(19, 'https://one.test/a', 'next', 'x'), 0, 2)).toEqual(['https://one.test/a']);
  });
});
