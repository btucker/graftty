import { useEffect, useRef, useState, type ReactNode } from 'react';

export interface MenuItem { title: string; icon?: ReactNode; danger?: boolean; run: () => void }

/** A button that opens a short list of commands. */
export function Menu({ label, className, children, items }: {
  label: string; className?: string; children: ReactNode; items: MenuItem[];
}) {
  const [open, setOpen] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const onDown = (event: MouseEvent) => { if (!root.current?.contains(event.target as Node)) setOpen(false); };
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') setOpen(false); };
    window.addEventListener('mousedown', onDown);
    window.addEventListener('keydown', onKey);
    return () => { window.removeEventListener('mousedown', onDown); window.removeEventListener('keydown', onKey); };
  }, [open]);
  return (
    <div className="menu" data-open={open} ref={root}>
      <button type="button" className={className} aria-label={label} title={label} aria-haspopup="menu" aria-expanded={open}
              onClick={() => setOpen(!open)}>{children}</button>
      {open ? (
        <div className="menu-items" role="menu">
          {items.map((item) => (
            <button key={item.title} type="button" role="menuitem" data-danger={item.danger}
                    onClick={() => { setOpen(false); item.run(); }}>{item.icon}{item.title}</button>
          ))}
        </div>
      ) : null}
    </div>
  );
}
