import { useEffect, type ReactNode } from 'react';

/** A modal form. Escape and the backdrop cancel it. */
export function Dialog({ title, children, action, danger = false, busy = false, problem, onSubmit, onClose }: {
  title: string; children?: ReactNode; action?: string; danger?: boolean; busy?: boolean; problem?: string | null;
  onSubmit?: () => void; onClose: () => void;
}) {
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') { event.stopPropagation(); onClose(); } };
    // Capture, so a focused terminal does not receive the key.
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [onClose]);
  return (
    <div className="dialog-backdrop" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <form className="dialog" role="dialog" aria-modal="true" aria-label={title}
            onSubmit={(event) => { event.preventDefault(); onSubmit?.(); }}>
        <h2>{title}</h2>
        {children}
        {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
        <div className="button-row">
          <button type="button" autoFocus={!onSubmit || danger} onClick={onClose}>{action ? 'Cancel' : 'Close'}</button>
          {action ? <button type="submit" data-primary={!danger} data-danger={danger} disabled={busy}>{action}</button> : null}
        </div>
      </form>
    </div>
  );
}
