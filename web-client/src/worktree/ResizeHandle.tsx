import { useRef, useState, type CSSProperties, type KeyboardEvent, type PointerEvent } from 'react';

/**
 * A divider that resizes by drag or arrow key. A drag moves only the divider
 * and reports its value once, at the end: every size change reaches a running
 * program, and agents reprint their screen for each one.
 */
export function ResizeHandle({ label, direction, value, min, max, step, inverted = false, pixels, style, onChange }: {
  label: string;
  /** The axis the divider moves along. */
  direction: 'horizontal' | 'vertical';
  value: number; min: number; max: number; step: number;
  /** Moving right or down lowers the value. */
  inverted?: boolean;
  /** How many pixels one unit of `value` covers now. */
  pixels: () => number;
  style?: CSSProperties;
  onChange: (value: number) => void;
}) {
  const start = useRef<number | null>(null);
  const [offset, setOffset] = useState(0);
  const sign = inverted ? -1 : 1;
  const at = (event: PointerEvent) => (direction === 'horizontal' ? event.clientX : event.clientY);
  const clamp = (next: number) => Math.min(max, Math.max(min, next));
  const dragged = (event: PointerEvent) => {
    const scale = pixels() * sign;
    return start.current === null || scale === 0 ? value : clamp(value + (at(event) - start.current) / scale);
  };
  const end = () => { start.current = null; setOffset(0); };
  const commit = (next: number) => { if (next !== value) onChange(next); };
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.altKey || event.ctrlKey || event.metaKey) return;
    const [less, more] = direction === 'horizontal' ? ['ArrowLeft', 'ArrowRight'] : ['ArrowUp', 'ArrowDown'];
    const next = { [less]: value - step * sign, [more]: value + step * sign, Home: min, End: max }[event.key];
    if (next === undefined) return;
    event.preventDefault();
    commit(clamp(next));
  };
  return (
    <div className="resize-handle" role="separator" tabIndex={0} aria-label={label} data-direction={direction} data-dragging={offset !== 0}
         aria-orientation={direction === 'horizontal' ? 'vertical' : 'horizontal'}
         aria-valuenow={Math.round(value)} aria-valuemin={Math.round(min)} aria-valuemax={Math.round(max)}
         style={{ ...style, transform: offset ? `translate${direction === 'horizontal' ? 'X' : 'Y'}(${offset}px)` : undefined }}
         onKeyDown={onKeyDown}
         // A press would take the keyboard from the terminal, whose arrow keys would then resize.
         onMouseDown={(event) => event.preventDefault()}
         onPointerDown={(event) => {
           if (event.button !== 0) return;
           // Captured, so a terminal under the pointer does not take the drag.
           event.currentTarget.setPointerCapture?.(event.pointerId);
           start.current = at(event);
         }}
         onPointerMove={(event) => { if (start.current !== null) setOffset((dragged(event) - value) * pixels() * sign); }}
         onPointerUp={(event) => { if (start.current !== null) { const next = dragged(event); end(); commit(next); } }}
         onPointerCancel={end} />
  );
}
