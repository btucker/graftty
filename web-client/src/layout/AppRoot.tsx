import type { ReactNode } from 'react';
import { useRouterState } from '@tanstack/react-router';
import { useIsDesktop } from '../hooks/useIsDesktop';
import { DesktopShell } from './DesktopShell';

export function AppRoot({ children }: { children: ReactNode }) {
  const isDesktop = useIsDesktop();
  const isAdding = useRouterState({ select: (s) => s.location.pathname }) === '/new';
  if (!isDesktop) return <>{children}</>;
  // The shell stays open behind the sheet, so its terminals stay connected.
  return (
    <>
      <div className="behind-sheet" inert={isAdding}><DesktopShell /></div>
      {isAdding ? <div className="dialog-backdrop"><div className="sheet" role="dialog" aria-modal="true" aria-label="Add worktree">{children}</div></div> : null}
    </>
  );
}
