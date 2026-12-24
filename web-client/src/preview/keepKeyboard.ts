/** A click cannot follow a keystroke this closely, so the person is still typing elsewhere. */
const TYPING_MS = 1000;
/** A page may focus a field as it opens. One that goes on after this many times wants the keys. */
const MAX_TAKES = 5;

/**
 * A script in a preview can focus its own fields, and then receives what the person types
 * for a terminal. No sandbox flag stops that, so this gives the keyboard back unless the
 * person pointed at the frame or tabbed into it, and reports a preview that keeps taking it.
 * Returns the cleanup.
 */
export function keepKeyboard(frame: HTMLIFrameElement, onPersistent: () => void): () => void {
  let previous = document.activeElement;
  let typedAt = -Infinity;
  let tabbed = false;
  let takes = 0;
  const focused = (event: FocusEvent) => { if (event.target !== frame) previous = event.target as Element; };
  const typed = (event: KeyboardEvent) => {
    tabbed = event.key === 'Tab';
    typedAt = tabbed ? -Infinity : performance.now();
  };
  const giveBack = () => {
    if (document.activeElement !== frame) return;
    if (previous instanceof HTMLElement && previous.isConnected && previous !== document.body) previous.focus({ preventScroll: true });
    else frame.blur();
  };
  const taken = () => {
    if (document.activeElement !== frame || tabbed) return;
    // A touch screen reports no pointer position to judge by.
    const canPoint = window.matchMedia?.('(any-hover: hover)').matches ?? false;
    if (!canPoint || (frame.matches(':hover') && performance.now() - typedAt > TYPING_MS)) return;
    // The browser is still moving focus into the frame here, and would undo a change.
    setTimeout(() => {
      giveBack();
      takes += 1;
      if (takes === MAX_TAKES) onPersistent();
    });
  };
  document.addEventListener('focusin', focused, true);
  window.addEventListener('keydown', typed, true);
  window.addEventListener('blur', taken);
  return () => {
    document.removeEventListener('focusin', focused, true);
    window.removeEventListener('keydown', typed, true);
    window.removeEventListener('blur', taken);
  };
}
