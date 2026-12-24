// web-client/src/layout/DesktopShell.test.tsx
import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';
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
  groups: [{ key: 'graftty', repoDisplayName: 'graftty', host: null, worktrees: [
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

const projects = vi.hoisted(() => ({ value: [] as unknown[] }));
vi.mock('../hooks/useProjects', () => ({ useProjects: () => projects.value }));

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
    first.sidebar = { id: 'p:a', projectID: 'connected:graftty', unseenAgentStop: { agentName: 'Claude', timestamp: 10 } };
    render(<DesktopShell />);
    expect(command).not.toHaveBeenCalled();
    fireEvent.click(within(screen.getByRole('navigation', { name: 'Worktrees' })).getByText('b'));
    expect(command.mock.calls).toEqual([[expect.objectContaining({ type: 'acknowledge_occurrence', worktreeID: '/wt/a' })]]);
    delete first.sidebar;
  });

  it('opens a new worktree once the host lists it', () => {
    const [group] = state.groups;
    const [a, b] = group.worktrees;
    try {
      state.groups = [{ ...group, worktrees: [a] }];
      location.state = { openedPath: '/wt/b' };
      const view = render(<DesktopShell />);
      expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s1');
      state.groups = [group];
      view.rerender(<DesktopShell />);
      expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s3');
      expect(mockNavigate).toHaveBeenCalledWith({ to: '/', replace: true });
    } finally {
      state.groups = [group];
    }
  });

  it('stays with a worktree chosen before the host lists the new one', () => {
    const [group] = state.groups;
    const [a, b] = group.worktrees;
    const c = { ...b, path: '/wt/c', displayName: 'c' };
    try {
      state.groups = [{ ...group, worktrees: [a, b] }];
      location.state = { openedPath: '/wt/c' };
      mockNavigate.mockImplementation(() => { location.state = {}; });
      const view = render(<DesktopShell />);
      fireEvent.click(within(screen.getByRole('navigation', { name: 'Worktrees' })).getByText('b'));
      state.groups = [{ ...group, worktrees: [a, b, c] }];
      view.rerender(<DesktopShell />);
      expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('b');
    } finally {
      mockNavigate.mockReset();
      state.groups = [group];
    }
  });

  it('skips a newly prompted worktree as a fallback but allows explicit selection', () => {
    location.state = { backgroundPath: '/wt/a' };
    render(<DesktopShell />);
    expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s3');
    fireEvent.click(within(screen.getByRole('navigation', { name: 'Worktrees' })).getByText('a'));
    expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s1');
  });

  // @spec WEB-12.13: When the open worktree is on another Mac and leaves the list, the web client shall keep it open as unavailable until it returns or the person chooses another, rather than move the keyboard to another worktree's terminal.
  it.each([['chosen', true], ['opened by default', false]])('keeps a worktree on another Mac open while that Mac is away (%s)', (_, choose) => {
    const [group] = state.groups;
    const [a, b] = group.worktrees;
    const remote = { ...b, path: 'relay-worktree-b', origin: { deviceID: { value: 'studio' }, deviceLabel: 'Studio', relayDepth: 1 } };
    const list = (...worktrees: unknown[]) => { state.groups = [{ ...group, worktrees: worktrees as typeof group.worktrees }]; };
    projects.value = [{ id: 'm', name: 'graftty', initials: 'GR', colorIndex: 0, isOnSeveralHosts: true, memberIDs: ['connected:graftty', 'studio:graftty'] }];
    try {
      list(...(choose ? [a, remote] : [remote, a]));
      const view = render(<DesktopShell />);
      if (choose) fireEvent.click(within(screen.getByRole('navigation', { name: 'Worktrees' })).getByText('b'));
      expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s3');

      list(a);
      view.rerender(<DesktopShell />);
      expect(screen.queryAllByTestId('tp')).toEqual([]);
      expect(screen.getByRole('status').textContent).toContain('b on Studio is not available');

      list(a, remote);
      view.rerender(<DesktopShell />);
      expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s3');

      list(a);
      view.rerender(<DesktopShell />);
      fireEvent.click(within(screen.getByRole('navigation', { name: 'Worktrees' })).getByText('a'));
      expect(screen.getAllByTestId('tp')[0].getAttribute('data-session')).toBe('s1');
    } finally {
      projects.value = [];
      state.groups = [group];
    }
  });

  it.each([{ kind: 'loading' }, { kind: 'error', message: 'offline' }])('does not call the list empty before it has one: $kind', (pending) => {
    const ready = { ...state };
    Object.assign(state, pending);
    try {
      render(<DesktopShell />);
      expect(screen.queryByText('No worktrees')).toBeNull();
    } finally {
      Object.assign(state, ready);
    }
  });

  describe('with several projects', () => {
    const [group] = state.groups;
    const [a, b] = group.worktrees;
    const project = (id: string, more: object = {}) =>
      ({ id, name: id, initials: id.slice(0, 2), colorIndex: 0, memberIDs: [id], isOnSeveralHosts: false, ...more });
    const inProject = (wt: object, projectID: string, more: object = {}) =>
      ({ ...wt, repoDisplayName: projectID, sidebar: { id: `${projectID}:x`, projectID }, ...more });
    const rows = [
      inProject(a, 'one', { repositoryID: '/r/one' }), inProject(b, 'one', { repositoryID: '/r/one' }),
      inProject(b, 'two', { path: '/wt/c', displayName: 'c', displayBranch: 'c', layout: { kind: 'leaf', sessionName: 's5', title: 'shell', attentionText: null, isBusy: false, attentionSource: null } }),
    ];
    const list = () => within(screen.getByRole('navigation', { name: 'Worktrees' }));
    const rail = () => within(screen.getByRole('navigation', { name: 'Projects' }));
    const choose = (name: string) => fireEvent.click(rail().getByRole('button', { name: new RegExp(`^${name},`) }));
    const open = () => screen.getAllByTestId('tp').map((t) => t.getAttribute('data-session'));

    beforeEach(() => {
      projects.value = [project('one'), project('two'), project('none')];
      state.groups = [{ ...group, worktrees: rows as unknown as typeof group.worktrees }];
    });
    afterEach(() => { projects.value = []; state.groups = [group]; });

    // @spec WEB-14.5: When the person chooses a project in the web project column, the application shall list only that project's worktrees and open the one last open there, or its first.
    it('lists one project and returns to its last worktree', () => {
      render(<DesktopShell />);
      expect(list().queryByText('c')).toBeNull();
      fireEvent.click(list().getByText('b'));
      choose('two');
      expect(open()).toEqual(['s5']);
      expect(list().queryByText('b')).toBeNull();
      choose('one');
      expect(open()).toEqual(['s3', 's4']);
    });

    it('lists a project without worktrees and keeps the open one', () => {
      render(<DesktopShell />);
      choose('none');
      expect(list().getByText('No worktrees')).toBeTruthy();
      expect(open()).toEqual(['s1', 's2']);
      choose('one');
      expect(list().getByText('a')).toBeTruthy();
    });

    it('stays in the project when its open worktree is deleted', () => {
      const [first, , c] = rows;
      const main = { ...c, path: '/wt/main', displayName: 'main', displayBranch: 'main', state: 'closed', layout: null };
      const show = (...worktrees: unknown[]) => { state.groups = [{ ...group, worktrees: worktrees as typeof group.worktrees }]; };
      show(first, c, main);
      const view = render(<DesktopShell />);
      choose('two');
      fireEvent.click(list().getByText('c'));
      show(first, main);
      view.rerender(<DesktopShell />);
      expect(rail().getByRole('button', { name: /^two,/ }).getAttribute('aria-current')).toBe('true');
      expect(list().getByText('main')).toBeTruthy();
      expect(screen.queryAllByTestId('tp')).toEqual([]);
    });

    // @spec WEB-14.6: When the person searches worktrees in the web client at desktop width, the application shall search every project, and opening a result shall choose its project.
    it('searches every project', () => {
      render(<DesktopShell />);
      const search = screen.getByRole('searchbox');
      fireEvent.change(search, { target: { value: 'two' } });
      fireEvent.click(list().getByText('c'));
      fireEvent.change(search, { target: { value: '' } });
      expect(list().getByText('c')).toBeTruthy();
      expect(list().queryByText('a')).toBeNull();
    });

    it('finds a project by the name it is shown under', () => {
      projects.value = [project('one', { name: 'shown-name' }), project('two')];
      render(<DesktopShell />);
      fireEvent.change(screen.getByRole('searchbox'), { target: { value: 'shown-n' } });
      expect(list().getByText('a')).toBeTruthy();
      expect(list().queryByText('c')).toBeNull();
    });

    it('starts a new worktree in the chosen project', () => {
      render(<DesktopShell />);
      fireEvent.click(screen.getByRole('button', { name: 'Add worktree' }));
      expect(mockNavigate).toHaveBeenCalledWith(expect.objectContaining({ state: expect.objectContaining({ repoPath: '/r/one' }) }));
    });
  });
});
