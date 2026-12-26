import type { Terminal } from 'ghostty-web';

/** The parts of ghostty-web's renderer that draw a frame and its scrollbar. */
interface Renderer {
  canvas: HTMLCanvasElement;
  ctx: CanvasRenderingContext2D;
  devicePixelRatio: number;
  render: (buffer: unknown, force?: boolean, viewportY?: number, scrollback?: unknown, opacity?: number) => void;
  renderScrollbar: (viewportY: number, scrollback: number, rows: number, opacity?: number) => void;
}
const BAR = { width: 8, margin: 4, shortest: 20 };

/**
 * ghostty-web blanks the last columns before it draws the scrollbar and does
 * not bring their text back. This draws the bar over the text instead, and
 * repaints the rows while the bar shows and once more when it has gone.
 */
export function overlayScrollbar(term: Terminal): void {
  const renderer = term.renderer as unknown as Renderer | undefined;
  if (!renderer?.render || !renderer.renderScrollbar) return;
  const render = renderer.render.bind(renderer);
  let shown = false;
  renderer.render = (buffer, force = false, viewportY = 0, scrollback, opacity = 1) => {
    const shows = opacity > 0;
    render(buffer, force || shows || shown, viewportY, scrollback, opacity);
    shown = shows;
  };
  renderer.renderScrollbar = (viewportY, scrollback, rows, opacity = 1) => {
    if (opacity <= 0 || scrollback === 0) return;
    const { canvas, ctx, devicePixelRatio: density } = renderer;
    const x = canvas.width / density - BAR.width - BAR.margin;
    const track = canvas.height / density - BAR.margin * 2;
    const thumb = Math.max(BAR.shortest, rows / (scrollback + rows) * track);
    ctx.fillStyle = `rgba(128, 128, 128, ${0.1 * opacity})`;
    ctx.fillRect(x, BAR.margin, BAR.width, track);
    ctx.fillStyle = `rgba(128, 128, 128, ${(viewportY > 0 ? 0.5 : 0.3) * opacity})`;
    ctx.fillRect(x, BAR.margin + (track - thumb) * (1 - viewportY / scrollback), BAR.width, thumb);
  };
}
