import { afterEach, expect, it, vi } from 'vitest';
import { cleanup, render, screen } from '@testing-library/react';
import { row } from '../testRows';

const path = 'graftty-cloud://cloud-1/a';
vi.mock('@tanstack/react-router', () => ({
  useParams: () => ({ path: encodeURIComponent(path) }), Link: (p: { children: string }) => <a href="/">{p.children}</a>,
}));
vi.mock('../chat/ChatPanel', () => ({ ChatPanel: (p: { worktreePath: string }) => <div data-testid="chat">{p.worktreePath}</div> }));
vi.mock('../hooks/useWorktreePanes', () => ({ useWorktreePanes: () => ({ kind: 'ready', groups: [], worktrees: [
  row('a', { path, layout: null, cloud: { provider: 'claude', phase: 'working', isPaused: false } }),
] }) }));

import { WorktreeDetailPage } from './worktree.$path';

afterEach(cleanup);

it('opens a cloud agent as a conversation on a phone', () => {
  render(<WorktreeDetailPage />);
  expect(screen.getByTestId('chat').textContent).toBe(path);
  expect(screen.getByRole('link', { name: '‹' })).toBeTruthy();
  // The stylesheet gives fields and buttons their phone form only inside a phone page.
  expect(screen.getByTestId('chat').closest('.compact-session')).toBeTruthy();
});
