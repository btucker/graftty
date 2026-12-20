import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, expect, test, vi } from 'vitest';
import { NewWorktreePage } from './new';

const navigateMock = vi.hoisted(() => vi.fn());

vi.mock('@tanstack/react-router', () => ({
  Link: ({ to, children, className }: { to: string; children: ReactNode; className?: string }) => (
    <a href={to} className={className}>{children}</a>
  ),
  useNavigate: () => navigateMock,
  useLocation: () => ({ state: { worktreeFocus: { path: '/prior', session: 'pane' } } }),
}));

interface RepoInfo {
  path: string;
  displayName: string;
  defaultBranchStatus?: {
    branchName: string;
    remoteRef: string;
    behindCount: number;
  } | null;
}

interface FetchSetup {
  repos: RepoInfo[];
  post?: (init?: RequestInit) => Promise<Response>;
  pull?: (init?: RequestInit) => Promise<Response>;
}

function jsonResponse(body: unknown, status = 200): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: async () => body,
  } as Response;
}

function installFetch({ repos, post, pull }: FetchSetup) {
  const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === 'string'
      ? input
      : input instanceof URL
        ? input.pathname
        : input.url;
    if (url === '/repos') return jsonResponse(repos);
    if (url === '/repos/default-branch/pull' && pull) return pull(init);
    if (url === '/worktrees' && post) return post(init);
    throw new Error(`unexpected fetch ${url}`);
  });
  vi.stubGlobal('fetch', fetchMock);
  return fetchMock;
}

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  navigateMock.mockReset();
});

// @spec WEB-7.17: When the Add worktree form is displayed, the application shall select the default agent, allow another provider and an optional multiline task description, and submit both without treating Return in the description as creation.
test('worktree creation selects an agent and sends its initial task', async () => {
  const user = userEvent.setup();
  let posted: Record<string, unknown> | null = null;
  installFetch({ repos: [{ path: '/repo', displayName: 'repo' }], post: async (init) => {
    posted = JSON.parse(init?.body as string) as Record<string, unknown>;
    return jsonResponse({ sessionName: 'agent-session', worktreePath: '/repo/.worktrees/task' });
  } });
  render(<NewWorktreePage />);
  const agent = await screen.findByLabelText('Agent') as HTMLSelectElement;
  expect(agent.value).toBe('');
  await user.selectOptions(agent, 'claude');
  await user.type(screen.getByLabelText('Worktree name'), 'task');
  await user.type(screen.getByLabelText('What do you want to do?'), 'Fix the tests.{Enter}Keep $(literal syntax).');
  expect(posted).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(posted).toMatchObject({ agent: {
    provider: 'claude', taskDescription: 'Fix the tests.\nKeep $(literal syntax).',
  } }));
  await waitFor(() => expect(navigateMock).toHaveBeenCalledWith({
    to: '/',
    state: { worktreeFocus: { path: '/prior', session: 'pane' }, backgroundPath: '/repo/.worktrees/task' },
  }));
  expect(navigateMock).toHaveBeenCalledTimes(1);
});

// @spec WEB-7.6: The bundled web client shall expose an "Add worktree" entry point on its root page that routes to `/new`. `/new` shall render a form containing (a) a repository picker populated from `GET /repos` (hidden when only one repo is tracked), (b) a worktree-name field, (c) a branch-name field defaulting to mirror the worktree-name field until the user types a differing branch name. Both name fields shall sanitize input live to the same allowed set as the native sheet (`A-Z a-z 0-9 . _ - /`, consecutive disallowed chars collapsing to a single `-`) and shall trim whitespace plus leading/trailing `-` / `.` at submit time. When creation succeeds with an initial prompt, the client shall return to the list or previous desktop pane. When creation succeeds without a prompt, the client shall navigate to `/session/<sessionName>`. If creation fails, then the client shall display the server error inline.
test('new worktree form mirrors, sanitizes, submits, and navigates', async () => {
  const user = userEvent.setup();
  const postedBodies: unknown[] = [];
  installFetch({
    repos: [
      { path: '/repo/alpha', displayName: 'alpha' },
      { path: '/repo/beta', displayName: 'beta' },
    ],
    post: async (init) => {
      postedBodies.push(JSON.parse(String(init?.body)));
      return jsonResponse({
        sessionName: 'graftty-abcdef12',
        worktreePath: '/repo/beta/.worktrees/my-feature/foo-x',
      });
    },
  });

  render(<NewWorktreePage />);

  const repo = await screen.findByLabelText('Repository') as HTMLSelectElement;
  expect([...repo.options].map((option) => option.textContent)).toEqual(['alpha', 'beta']);
  await user.selectOptions(repo, '/repo/beta');

  const worktreeName = screen.getByLabelText('Worktree name') as HTMLInputElement;
  const branchName = screen.getByLabelText('Branch') as HTMLInputElement;
  await user.type(worktreeName, ' my feature/foo!');
  expect(worktreeName.value).toBe('-my-feature/foo-');
  expect(branchName.value).toBe('-my-feature/foo-');

  await user.clear(branchName);
  await user.type(branchName, 'release candidate');
  expect(branchName.value).toBe('release-candidate');

  await user.type(worktreeName, 'x');
  expect(worktreeName.value).toBe('-my-feature/foo-x');
  expect(branchName.value).toBe('release-candidate');

  await user.click(screen.getByRole('button', { name: 'Create' }));

  await waitFor(() => {
    expect(navigateMock).toHaveBeenCalledWith({
      to: '/session/$name',
      params: { name: 'graftty-abcdef12' },
    });
  });
  expect(postedBodies).toEqual([{
    repoPath: '/repo/beta',
    worktreeName: 'my-feature/foo-x',
    branchName: 'release-candidate',
    agent: { taskDescription: '' },
  }]);
});

test('a late response after leaving the form does not override newer navigation', async () => {
  const user = userEvent.setup();
  let finish!: (response: Response) => void;
  const response = new Promise<Response>(resolve => { finish = resolve; });
  installFetch({ repos: [{ path: '/repo', displayName: 'repo' }], post: () => response });
  const form = render(<NewWorktreePage />);
  await user.type(await screen.findByLabelText('Worktree name'), 'task');
  await user.type(screen.getByLabelText('What do you want to do?'), 'Fix tests');
  await user.click(screen.getByRole('button', { name: 'Create' }));
  form.unmount();
  finish(jsonResponse({ sessionName: 'agent', worktreePath: '/repo/.worktrees/task' }));
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(navigateMock).not.toHaveBeenCalled();
});

test('a whitespace-only task still opens the new session', async () => {
  const user = userEvent.setup();
  installFetch({
    repos: [{ path: '/repo', displayName: 'repo' }],
    post: async () => jsonResponse({ sessionName: 'new', worktreePath: '/repo/.worktrees/new' }),
  });
  render(<NewWorktreePage />);
  await user.type(await screen.findByLabelText('Worktree name'), 'new');
  await user.type(screen.getByLabelText('What do you want to do?'), ' {Enter} ');
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(navigateMock).toHaveBeenCalledWith({ to: '/session/$name', params: { name: 'new' } }));
});

test('new worktree form hides repository picker when only one repo exists', async () => {
  installFetch({
    repos: [{ path: '/repo/alpha', displayName: 'alpha' }],
    post: async () => jsonResponse({ sessionName: 'graftty-one', worktreePath: '/repo/alpha/.worktrees/one' }),
  });

  render(<NewWorktreePage />);

  await screen.findByLabelText('Worktree name');
  expect(screen.queryByLabelText('Repository')).toBeNull();
});

test('new worktree form renders server errors inline', async () => {
  const user = userEvent.setup();
  installFetch({
    repos: [{ path: '/repo/alpha', displayName: 'alpha' }],
    post: async () => jsonResponse({ error: 'fatal: branch already exists' }, 409),
  });

  render(<NewWorktreePage />);

  await user.type(await screen.findByLabelText('Worktree name'), 'feature-x');
  await user.click(screen.getByRole('button', { name: 'Create' }));

  expect(await screen.findByText('fatal: branch already exists')).toBeTruthy();
  expect(navigateMock).not.toHaveBeenCalled();
});

// @spec WEB-7.11: When `/new` is creating a new branch and the selected repository's default checkout is behind its origin default branch, the web client shall offer to pull the default checkout before posting `POST /worktrees`; accepting the offer shall call `POST /repos/default-branch/pull` with `{repoPath}` and shall leave worktree creation pending until the user submits again after the pull succeeds.
test('new worktree form offers to pull a stale default checkout before creating', async () => {
  const user = userEvent.setup();
  const postedBodies: unknown[] = [];
  const pullBodies: unknown[] = [];
  installFetch({
    repos: [{
      path: '/repo/alpha',
      displayName: 'alpha',
      defaultBranchStatus: {
        branchName: 'main',
        remoteRef: 'origin/main',
        behindCount: 2,
      },
    }],
    pull: async (init) => {
      pullBodies.push(JSON.parse(String(init?.body)));
      return jsonResponse({ ok: true });
    },
    post: async (init) => {
      postedBodies.push(JSON.parse(String(init?.body)));
      return jsonResponse({
        sessionName: 'graftty-after-pull',
        worktreePath: '/repo/alpha/.worktrees/feature-x',
      });
    },
  });

  render(<NewWorktreePage />);

  await user.type(await screen.findByLabelText('Worktree name'), 'feature-x');
  await user.selectOptions(screen.getByLabelText('Agent'), 'claude');
  await user.type(screen.getByLabelText('What do you want to do?'), 'Fix tests.{Enter}Keep this context.');
  await user.click(screen.getByRole('button', { name: 'Create' }));

  expect(await screen.findByText(/main is 2 commits behind origin\/main/)).toBeTruthy();
  expect(postedBodies).toEqual([]);

  await user.click(screen.getByRole('button', { name: 'Pull First' }));
  await waitFor(() => expect(pullBodies).toEqual([{ repoPath: '/repo/alpha' }]));
  expect(screen.queryByText(/main is 2 commits behind origin\/main/)).toBeNull();
  expect((screen.getByLabelText('Agent') as HTMLSelectElement).value).toBe('claude');
  expect((screen.getByLabelText('What do you want to do?') as HTMLTextAreaElement).value).toBe('Fix tests.\nKeep this context.');

  await user.click(screen.getByRole('button', { name: 'Create' }));

  await waitFor(() => {
    expect(navigateMock).toHaveBeenCalledWith({
      to: '/',
      state: { worktreeFocus: { path: '/prior', session: 'pane' }, backgroundPath: '/repo/alpha/.worktrees/feature-x' },
    });
  });
  expect(postedBodies).toEqual([{
    repoPath: '/repo/alpha',
    worktreeName: 'feature-x',
    branchName: 'feature-x',
    agent: { provider: 'claude', taskDescription: 'Fix tests.\nKeep this context.' },
  }]);
});

test('new worktree form creates immediately when declining the default-branch pull offer', async () => {
  const user = userEvent.setup();
  const postedBodies: unknown[] = [];
  installFetch({
    repos: [{
      path: '/repo/alpha',
      displayName: 'alpha',
      defaultBranchStatus: {
        branchName: 'main',
        remoteRef: 'origin/main',
        behindCount: 1,
      },
    }],
    post: async (init) => {
      postedBodies.push(JSON.parse(String(init?.body)));
      return jsonResponse({
        sessionName: 'graftty-create-anyway',
        worktreePath: '/repo/alpha/.worktrees/feature-y',
      });
    },
  });

  render(<NewWorktreePage />);

  await user.type(await screen.findByLabelText('Worktree name'), 'feature-y');
  await user.click(screen.getByRole('button', { name: 'Create' }));

  expect(await screen.findByText(/main is 1 commit behind origin\/main/)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Create Anyway' }));

  await waitFor(() => {
    expect(navigateMock).toHaveBeenCalledWith({
      to: '/session/$name',
      params: { name: 'graftty-create-anyway' },
    });
  });
  expect(postedBodies).toEqual([{
    repoPath: '/repo/alpha',
    worktreeName: 'feature-y',
    branchName: 'feature-y',
    agent: { taskDescription: '' },
  }]);
});

// @spec WEB-7.7: When `AppState.repos` is empty (no repositories tracked yet), the `/new` route shall render an empty-state message directing the user to open a repository in the native Graftty app first, with a back-link to `/`. The web client shall not implement repository-adding (the Mac-side file dialog + security-scoped bookmark mint has no web equivalent in Phase 2).
test('new worktree route renders empty state when no repos are tracked', async () => {
  installFetch({ repos: [] });

  render(<NewWorktreePage />);

  expect(await screen.findByText('No repositories tracked. Open one in Graftty first.')).toBeTruthy();
  expect(screen.getByRole('link', { name: /Back to sessions/ }).getAttribute('href')).toBe('/');
  expect(screen.queryByLabelText('Worktree name')).toBeNull();
});
