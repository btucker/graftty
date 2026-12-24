import type { CSSProperties } from 'react';
import claude from './claude.png?inline';
import codex from './codex.png?inline';

/** Outlines on a 16-point grid, in the weight and shapes of the Mac app's symbols. */
const PATHS = {
  plus: 'M8 3v10M3 8h10',
  close: 'M4 4l8 8M12 4l-8 8',
  more: 'M3.5 8h.01M8 8h.01M12.5 8h.01',
  search: 'M7 11.5a4.5 4.5 0 1 0 0-9 4.5 4.5 0 0 0 0 9ZM10.3 10.3 13.5 13.5',
  left: 'M10 3 5 8l5 5',
  right: 'M6 3l5 5-5 5',
  down: 'M3 6l5 5 5-5',
  terminal: 'M3 3h10a1.5 1.5 0 0 1 1.5 1.5v7A1.5 1.5 0 0 1 13 13H3a1.5 1.5 0 0 1-1.5-1.5v-7A1.5 1.5 0 0 1 3 3ZM4.5 6l2 2-2 2M8 10h3',
  chat: 'M3.5 2.5h9A1.5 1.5 0 0 1 14 4v5.5a1.5 1.5 0 0 1-1.5 1.5H8l-3.5 2.8V11h-1A1.5 1.5 0 0 1 2 9.5V4a1.5 1.5 0 0 1 1.5-1.5Z',
  agents: 'M3 2.5h10v4.5H3zM3 9h10v4.5H3zM5 4.75h2M5 11.25h2',
  sidebar: 'M3 3h10a1.5 1.5 0 0 1 1.5 1.5v7A1.5 1.5 0 0 1 13 13H3a1.5 1.5 0 0 1-1.5-1.5v-7A1.5 1.5 0 0 1 3 3ZM10 3v10M11.7 5.5h1M11.7 7.5h1',
  document: 'M4.5 1.8h4.7L12.5 5v8.2a1 1 0 0 1-1 1h-7a1 1 0 0 1-1-1V2.8a1 1 0 0 1 1-1ZM9 2v3.3h3.3M5.8 8h4.4M5.8 10.5h4.4',
  branch: 'M4.5 5v6M4.5 5a1.6 1.6 0 1 0 0-3.2 1.6 1.6 0 0 0 0 3.2ZM4.5 14.2a1.6 1.6 0 1 0 0-3.2 1.6 1.6 0 0 0 0 3.2ZM11.5 6.8a1.6 1.6 0 1 0 0-3.2 1.6 1.6 0 0 0 0 3.2ZM11.5 6.8c0 2.6-7 1.4-7 4.2',
  pull: 'M4 5v6M4 5a1.6 1.6 0 1 0 0-3.2A1.6 1.6 0 0 0 4 5ZM4 14.2A1.6 1.6 0 1 0 4 11a1.6 1.6 0 0 0 0 3.2ZM12 14.2a1.6 1.6 0 1 0 0-3.2 1.6 1.6 0 0 0 0 3.2ZM12 11V5.5A1.5 1.5 0 0 0 10.5 4H8M9.7 2 7.7 4l2 2',
  up: 'M8 13V3M3.8 7.2 8 3l4.2 4.2',
  stop: 'M4.5 4.5h7v7h-7z',
  paperclip: 'M12.8 7.3 8 12.1a3 3 0 0 1-4.3-4.3l5.2-5.1a2 2 0 0 1 2.9 2.9l-5.2 5.1a1 1 0 0 1-1.5-1.4l4.6-4.6',
  slash: 'M10 3 6 13',
  expand: 'M9.5 2.5h4v4M13.5 2.5 9 7M6.5 13.5h-4v-4M2.5 13.5 7 9',
  shrink: 'M13 7H9V3M9 7l4.5-4.5M3 9h4v4M7 9l-4.5 4.5',
  queue: 'M2.5 4h11M2.5 8h7M2.5 12h7M12.5 8v5M10.5 11l2 2 2-2',
  moon: 'M13 9.8A5.5 5.5 0 1 1 6.2 3a4.5 4.5 0 0 0 6.8 6.8Z',
  sparkle: 'M8 1.8 9.6 6.4 14.2 8 9.6 9.6 8 14.2 6.4 9.6 1.8 8l4.6-1.6Z',
} as const;

export type IconName = keyof typeof PATHS;

export function Icon({ name, size = 16 }: { name: IconName; size?: number }) {
  const filled = name === 'stop' || name === 'sparkle';
  return (
    <svg className="icon" width={size} height={size} viewBox="0 0 16 16" fill={filled ? 'currentColor' : 'none'} stroke="currentColor"
         strokeWidth={name === 'more' ? 2 : 1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d={PATHS[name]} />
    </svg>
  );
}

const MARKS: Record<string, string> = { claude, codex };

/** An agent's provider, in the colour of the text around it. */
export function ProviderIcon({ provider, size = 14 }: { provider: string; size?: number }) {
  const mark = MARKS[provider];
  if (!mark) return <Icon name={provider === 'antigravity' ? 'sparkle' : 'terminal'} size={size} />;
  return <span className="provider-icon" aria-hidden="true" style={{ width: size, height: size, '--mark': `url("${mark}")` } as CSSProperties} />;
}
