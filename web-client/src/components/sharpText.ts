import type { Terminal } from 'ghostty-web';

interface Metrics { width: number; height: number; baseline: number }
/** What ghostty-web's renderer keeps to itself. It reads the density once, when the terminal opens. */
interface Renderer {
  canvas: HTMLCanvasElement;
  ctx: CanvasRenderingContext2D;
  devicePixelRatio: number;
  fontSize: number;
  fontFamily: string;
  metrics: Metrics;
  measureFont: () => Metrics;
}

/**
 * Draws a terminal's text at the screen's pixel density, and keeps to it when
 * the window changes display or the page zooms. `refit` runs after such a change.
 */
export function keepTextSharp(term: Terminal, refit: () => void, signal: AbortSignal): void {
  const renderer = term.renderer as unknown as Renderer | undefined;
  if (!renderer?.canvas || !renderer.ctx) return;
  keepSizeWhole(renderer.canvas, 'width');
  keepSizeWhole(renderer.canvas, 'height');
  const plain = renderer.measureFont.bind(renderer);
  renderer.measureFont = () => measure(renderer, plain());
  const follow = () => {
    renderer.devicePixelRatio = window.devicePixelRatio || 1;
    renderer.metrics = renderer.measureFont();
    // The query names one density, so each change needs a new one.
    window.matchMedia?.(`(resolution: ${renderer.devicePixelRatio}dppx)`)
      .addEventListener('change', () => { follow(); refit(); }, { once: true, signal });
  };
  follow();
}

/** The font's own cell, a whole number of screen pixels in size, as Ghostty makes it. */
function measure({ ctx, devicePixelRatio: density, fontSize, fontFamily }: Renderer, fallback: Metrics): Metrics {
  const whole = (length: number) => Math.max(1, Math.round(length * density)) / density;
  ctx.font = `${fontSize}px ${fontFamily}`;
  const { width, fontBoundingBoxAscent: above, fontBoundingBoxDescent: below } = ctx.measureText('M');
  if (!width || !above || below === undefined) {
    return { width: whole(fallback.width), height: whole(fallback.height), baseline: whole(fallback.baseline) };
  }
  return { width: whole(width), height: whole(above + below), baseline: whole(above) };
}

/**
 * A canvas drops the fraction of its size. The renderer compares the size with
 * the one it asked for on every frame and redraws everything when they differ,
 * so report what it asked for and give the canvas the nearest whole size.
 */
function keepSizeWhole(canvas: HTMLCanvasElement, side: 'width' | 'height'): void {
  const own = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, side)!;
  let asked: number = own.get!.call(canvas);
  Object.defineProperty(canvas, side, {
    configurable: true,
    get: () => asked,
    set: (size: number) => { asked = size; own.set!.call(canvas, Math.round(size)); },
  });
}
