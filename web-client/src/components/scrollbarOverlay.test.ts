import { expect, it, vi } from 'vitest';
import type { Terminal } from 'ghostty-web';
import { overlayScrollbar } from './scrollbarOverlay';

/** Records what is painted, as ghostty-web's renderer does: rows when forced, then the bar while it is visible. */
function fakeTerminal() {
  const painted: string[] = [];
  const renderer = {
    canvas: { width: 800, height: 600 }, devicePixelRatio: 2,
    ctx: { fillStyle: '', fillRect: vi.fn(() => painted.push('bar')) },
    render(_buffer: unknown, force = false, viewportY = 0, _lines?: unknown, opacity = 1) {
      if (force) painted.push('rows');
      if (opacity > 0) this.renderScrollbar(viewportY, 100, 24, opacity);
    },
    renderScrollbar(..._bar: number[]) { painted.push('blank'); },
  };
  const frame = (opacity: number) => { painted.length = 0; renderer.render(null, false, 5, null, opacity); return [...painted]; };
  return { frame, renderer, term: { renderer } as unknown as Terminal };
}

// @spec WEB-5.17: While a web terminal's scrollbar shows or fades, the application shall draw it over the text and shall leave every column readable once it is gone.
it('@spec WEB-5.17 repaints the text under the scrollbar', () => {
  const { frame, renderer, term } = fakeTerminal();
  overlayScrollbar(term);
  expect(frame(0)).toEqual([]);
  expect(frame(1)).toEqual(['rows', 'bar', 'bar']);
  expect(frame(0.1)).toEqual(['rows', 'bar', 'bar']);
  expect(frame(0)).toEqual(['rows']);
  expect(frame(0)).toEqual([]);
  // Within the canvas, in CSS pixels.
  expect(renderer.ctx.fillRect.mock.calls[0]).toEqual([388, 4, 8, 292]);
});

it('draws no bar without scrollback', () => {
  const { renderer, term } = fakeTerminal();
  overlayScrollbar(term);
  renderer.renderScrollbar(0, 0, 24, 1);
  expect(renderer.ctx.fillRect).not.toHaveBeenCalled();
});
