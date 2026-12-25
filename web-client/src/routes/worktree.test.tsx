import { afterEach, expect, it, vi } from 'vitest';
import { act, cleanup, render, screen } from '@testing-library/react';
import { row } from '../testRows';

const path = 'graftty-cloud://cloud-1/a';
vi.mock('@tanstack/react-router', () => ({
  useParams: () => ({ path: encodeURIComponent(path) }), Link: ({ to, ...rest }: { to: string }) => <a href={to} {...rest} />,
}));
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { worktreePath: string }) => <div data-testid="chat">{p.worktreePath}</div> }));
vi.mock('../hooks/useWorktreePanes', () => ({ useWorktreePanes: () => ({ kind: 'ready', groups: [], worktrees: [
  row('a', { path, layout: null, cloud: { provider: 'claude', phase: 'working', isPaused: false } }),
] }) }));

import { WorktreeDetailPage } from './worktree.$path';

afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

it('opens a cloud agent as a conversation on a phone', () => {
  render(<WorktreeDetailPage />);
  expect(screen.getByTestId('chat').textContent).toBe(path);
  expect(screen.getByRole('link', { name: 'Back to worktrees' })).toBeTruthy();
  // The stylesheet gives fields and buttons their phone form only inside a phone page.
  expect(screen.getByTestId('chat').closest('.compact-session')).toBeTruthy();
});

it('keeps a cloud agent’s composer above the software keyboard', () => {
  const visible = Object.assign(new EventTarget(), { width: 390, height: 640 });
  vi.stubGlobal('visualViewport', visible);
  render(<WorktreeDetailPage />);
  const page = screen.getByTestId('chat').closest<HTMLElement>('.compact-session')!;
  visible.height = 300;
  act(() => { visible.dispatchEvent(new Event('resize')); });
  expect(page.style.height).toBe('300px');
});
