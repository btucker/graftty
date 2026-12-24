import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Terminal } from 'ghostty-web';
import { keepTextSharp } from './sharpText';

/** A renderer that sizes its canvas and checks it each frame, as ghostty-web's does. */
function fakeTerminal(cols: number, rows: number) {
  const canvas = document.createElement('canvas');
  const renderer = {
    canvas, devicePixelRatio: 1, fontSize: 14, fontFamily: 'Menlo', repaints: 0,
    metrics: { width: 9, height: 13, baseline: 12 },
    ctx: { font: '', measureText: () => ({ width: 8.43, fontBoundingBoxAscent: 13, fontBoundingBoxDescent: 3.3 }) },
    measureFont: () => ({ width: 9, height: 13, baseline: 12 }),
    getMetrics() { return { ...this.metrics }; },
    frame() {
      const width = cols * this.metrics.width; const height = rows * this.metrics.height;
      if (canvas.width === width * this.devicePixelRatio && canvas.height === height * this.devicePixelRatio) return;
      canvas.style.width = `${width}px`; canvas.style.height = `${height}px`;
      canvas.width = width * this.devicePixelRatio; canvas.height = height * this.devicePixelRatio;
      this.repaints += 1;
    },
  };
  return { renderer, term: { renderer } as unknown as Terminal };
}

/** The screen's density, with the notices a browser sends when it changes. */
function screenOf(density: number) {
  const listeners = new Set<() => void>();
  vi.stubGlobal('devicePixelRatio', density);
  vi.stubGlobal('matchMedia', () => ({
    addEventListener: (_: string, run: () => void, options: { signal: AbortSignal }) => {
      listeners.add(run); options.signal.addEventListener('abort', () => listeners.delete(run));
    },
  }));
  return (next: number) => {
    vi.stubGlobal('devicePixelRatio', next);
    const told = [...listeners]; listeners.clear(); told.forEach((run) => run());
  };
}
/** The canvas's real width, which the terminal's own reading of it hides. */
const drawn = (canvas: HTMLCanvasElement) => Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, 'width')!.get!.call(canvas) as number;

afterEach(() => vi.unstubAllGlobals());

// @spec WEB-5.16: While a web terminal is open, the application shall draw its text at the screen's current pixel density with cells a whole number of screen pixels in size, including after the window moves to another display or the page zooms.
describe('sharp terminal text', () => {
  it('follows the window to a denser display', () => {
    const move = screenOf(1);
    const { renderer, term } = fakeTerminal(80, 24);
    const refit = vi.fn();
    keepTextSharp(term, refit, new AbortController().signal);
    renderer.frame();
    move(2);
    renderer.frame();
    expect(renderer.devicePixelRatio).toBe(2);
    expect(drawn(renderer.canvas)).toBe(80 * 17); // 8.43 px is 17 of the denser screen's pixels
    expect(refit).toHaveBeenCalledTimes(1);
    move(1);
    expect(renderer.devicePixelRatio).toBe(1);
  });

  it.each([1, 1.1, 1.25, 1.5, 1.75, 2, 2.2, 2.5, 3])('keeps cells on whole pixels and repaints once at %s', (density) => {
    screenOf(density);
    for (const cols of [77, 80, 133]) {
      const { renderer, term } = fakeTerminal(cols, 31);
      keepTextSharp(term, () => {}, new AbortController().signal);
      const cell = Math.round(8.43 * density);
      for (let frame = 0; frame < 3; frame += 1) renderer.frame();
      expect(renderer.metrics.width * density).toBeCloseTo(cell, 6);
      expect(renderer.metrics.baseline * density).toBeCloseTo(Math.round(13 * density), 6);
      expect(drawn(renderer.canvas)).toBe(cols * cell);
      expect(renderer.repaints).toBe(1);
    }
  });

  it('leaves room for letters that hang below the line', () => {
    screenOf(2);
    const { renderer, term } = fakeTerminal(80, 24);
    keepTextSharp(term, () => {}, new AbortController().signal);
    expect(renderer.metrics).toEqual({ width: 8.5, height: 16.5, baseline: 13 });
    expect(renderer.measureFont()).toEqual(renderer.metrics);
  });

  it('stops following a closed terminal', () => {
    const move = screenOf(1);
    const { renderer, term } = fakeTerminal(80, 24);
    const closed = new AbortController();
    keepTextSharp(term, () => {}, closed.signal);
    closed.abort();
    move(2);
    expect(renderer.devicePixelRatio).toBe(1);
  });
});
