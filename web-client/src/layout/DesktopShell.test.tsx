// web-client/src/layout/DesktopShell.test.tsx
import { describe, it, expect, vi, afterEach } from 'vitest';
import { render, cleanup, screen, fireEvent, within } from '@testing-library/react';

const search: { path?: string } = {};
const location = { state: {} };
const mockNavigate = vi.fn();
vi.mock('@tanstack/react-router', () => ({ useNavigate: () => mockNavigate, useSearch: () => search, useLocation: () => location }));
vi.mock('../components/TerminalPane', () => ({
  TerminalPane: (p: { sessionName: string; autoFocus?: boolean }) =>
    <div data-testid="tp" data-session={p.sessionName} data-autofocus={String(p.autoFocus)} />,
}));
const state = {
  kind: 'ready' as const,
  worktrees: [] as unknown[],
  groups: [{ repoDisplayName: 'graftty', worktrees: [
    {
      path: '/wt/a', displayName: 'a', repoDisplayName: 'graftty', displayBranch: 'a', state: 'running',
      isMainCheckout: false, prBadge: null, stats: null, attentionText: null,
      layout: { kind: 'split', direction: 'horizontal', ratio: 0.5,
        left: { kind: 'leaf', sessionName: 's1', title: 'bash', attentionText: null, isBusy: false, attentionSource: null },
        right: { kind: 'leaf', sessionName: 's2', title: 'claude', attentionText: null, isBusy: false, attentionSource: null } },
    },
    {
      path: '/wt/b', displayName: 'b', repoDisplayName: 'graftty', displayBranch: 'b', state: 'running',
      isMainCheckout: false, prBadge: null, stats: null, attentionText: null,
      layout: { kind: 'split', direction: 'horizontal', ratio: 0.5,
        left: { kind: 'leaf', sessionName: 's3', title: 'bash', attentionText: null, isBusy: false, attentionSource: null },
        right: { kind: 'leaf', sessionName: 's4', title: 'claude', attentionText: null, isBusy: false, attentionSource: null } },
    },
  ] }],
};
vi.mock('../hooks/useWorktreePanes', async () => {
  const actual = await vi.importActual<typeof import('../hooks/useWorktreePanes')>('../hooks/useWorktreePanes');
  return { ...actual, useWorktreePanes: () => state };
});

const command = vi.hoisted(() => vi.fn(async (_: unknown) => ({ type: 'ok' })));
vi.mock('../host', async (original) => ({ ...(await original<typeof import('../host')>()), worktreeCommand: command }));

import { DesktopShell } from './DesktopShell';

afterEach(() => { cleanup(); delete search.path; location.state = {}; mockNavigate.mockClear(); localStorage.clear(); });

// @spec WEB-9.7: While at desktop width, the application shall render the selected worktree panes as fully interactive terminals with click-to-focus keyboard routing, showing its agents on the stage with shells in a terminal drawer when the worktree has agents, and the host split layout otherwise.
describe('DesktopShell', () => {
  it('auto-selects the first worktree and renders its interactive panes', () => {
    render(<DesktopShell />);
    const tps = screen.getAllByTestId('tp');
    expect(tps.map((t) => t.getAttribute('data-session')).sort()).toEqual(['s1', 's2']);
  });

  it('focuses the clicked pane (autoFocus flips to that tile)', () => {
    render(<DesktopShell />);
    fireEvent.mouseDown(screen.getAllByTestId('tp')[1]);
    const s2 = screen.getAllByTestId('tp').find((t) => t.getAttribute('data-session') === 's2');
    expect(s2?.getAttribute('data-autofocus')).toBe('true');
  });

  it('honors ?path= deep-link, selecting the named worktree instead of the first', () => {
    search.path = encodeURIComponent('/wt/b');
    render(<DesktopShell />);
    const tps = screen.getAllByTestId('tp');
    expect(tps.map((t) => t.getAttribute('data-session')).sort()).toEqual(['s3', 's4']);
  });

  it('marks a finished turn seen when the person selects another worktree', () => {
    const first = state.groups[0].worktrees[0] as { sidebar?: object };
    first.sidebar = { id: 'p:a', projectID: 'p', unseenAgentStop: { agentName: 'Claude', timestamp: 10 } };
    render(<DesktopShell />);
    expect(command).not.toHaveBeenCalled();
    fireEvent.click(within(screen.getByRole('navigation')).getByText('b'));
    expect(command.mock.calls).toEqual([[expect.objectContaining({ type: 'acknowledge_occurrence', worktreeID: '/wt/a' })]]);
    delete first.sidebar;
  });

  it('restores the previous worktree and pane after prompted creation', () => {
    const view = render(<DesktopShell />);
    fireEvent.click(within(screen.getByRole('navigation')).getByText('b'));
    fireEvent.mouseDown(screen.getAllByTestId('tp')[1]);
    fireEvent.click(screen.getByText('+ Add worktree'));
    const worktreeFocus = { path: '/wt/b', session: 's4' };
    expect(mockNavigate).toHaveBeenCalledWith({ to: '/new', state: { worktreeFocus } });
    view.unmount();
    location.state = { worktreeFocus, backgroundPath: '/wt/a' };
    render(<DesktopShell />);
    const focused = screen.getAllByTestId('tp').find(t => t.getAttribute('data-autofocus') === 'true');
    expect(focused?.getAttribute('data-session')).toBe('s4');
  });

  it('skips a newly prompted worktree as a fallback but allows explicit selection', () => {
    location.state = { backgroundPath: '/wt/a' };
    render(<DesktopShell />);
    expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s3');
    fireEvent.click(within(screen.getByRole('navigation')).getByText('a'));
    expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s1');
  });
});
