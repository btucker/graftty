import { preferences } from '../preferences';
import { useEffect, useState } from 'react';
import { swiftNow } from './agentCards';

/** The right-hand column, the same for every worktree as on the Mac. */
interface Column { shown: boolean; width: number }
export const COLUMN = { min: 180, max: 600, width: 220 };
const KEY = 'graftty.column';

function read(): Column {
  try {
    const { shown = true, width = COLUMN.width } = (JSON.parse(preferences().getItem(KEY) ?? '{}') ?? {}) as Partial<Column>;
    return { shown: shown !== false, width: Number.isFinite(width) ? Math.min(COLUMN.max, Math.max(COLUMN.min, width)) : COLUMN.width };
  } catch { return { shown: true, width: COLUMN.width }; }
}

export function useColumn(): [Column, (change: Partial<Column>) => void] {
  const [column, setColumn] = useState(read);
  return [column, (change) => {
    const next = { ...column, ...change };
    setColumn(next);
    try { preferences().setItem(KEY, JSON.stringify(next)); } catch { /* Private browsing: keep it for this visit. */ }
  }];
}

/** When the person last left this worktree in this browser, in Swift seconds. */
export function useLastLeft(path: string): number | null {
  const key = `graftty.left.${path}`;
  const [since] = useState(() => {
    try { return Number(preferences().getItem(key)) || null; } catch { return null; }
  });
  useEffect(() => {
    const leave = () => { try { preferences().setItem(key, String(swiftNow())); } catch { /* Private browsing. */ } };
    window.addEventListener('pagehide', leave);
    return () => { window.removeEventListener('pagehide', leave); leave(); };
  }, [key]);
  return since;
}
