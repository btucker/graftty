/**
 * Keeps `element` the size of the visible part of the page until `signal` aborts (WEB-5.7).
 *
 * When the software keyboard opens, iOS and Android shrink `visualViewport.height` but leave
 * `window.innerHeight` and the CSS viewport units alone, so an element sized to those extends
 * under the keyboard. Width is tracked too: Android sometimes changes it when the keyboard opens.
 */
export function fitToVisibleViewport(element: HTMLElement, signal: AbortSignal) {
  const viewport = window.visualViewport;
  let lastWidth = -1;
  let lastHeight = -1;
  const apply = () => {
    const width = viewport ? viewport.width : window.innerWidth;
    const height = viewport ? viewport.height : window.innerHeight;
    // iOS fires `scroll` continuously while the keyboard animates, so skip unchanged sizes.
    if (width === lastWidth && height === lastHeight) return;
    lastWidth = width;
    lastHeight = height;
    element.style.width = `${width}px`;
    element.style.height = `${height}px`;
  };
  apply();
  // `scroll` fires when iOS pans around the keyboard without resizing.
  viewport?.addEventListener('resize', apply, { signal });
  viewport?.addEventListener('scroll', apply, { signal });
  window.addEventListener('resize', apply, { signal });
}
