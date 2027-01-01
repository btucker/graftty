import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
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
  useLocation: () => ({ state: {} }),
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
  details?: object;
  models?: string[];
}

function jsonResponse(body: unknown, status = 200): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: async () => body,
  } as Response;
}

/** Opens the folded names and branches, once the projects have loaded. */
const showOptions = async () => { fireEvent.click(await screen.findByRole('button', { name: 'Worktree options' })); };

function installFetch({ repos, post, pull, details, models = [] }: FetchSetup) {
  const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === 'string'
      ? input
      : input instanceof URL
        ? input.pathname
        : input.url;
    if (url === '/repos') return jsonResponse(repos);
    if (url === '/repos/default-branch/pull' && pull) return pull(init);
    if (url === '/worktrees' && post) return post(init);
    if (url === '/host/worktree-management') {
      return jsonResponse(String(init?.body).includes('list_repositories')
        ? { type: 'repositories', repositories: repos.map(({ path }) => ({ id: path, branches: [], ...details })) }
        : { type: 'agent_models', agentModels: models });
    }
    throw new Error(`unexpected fetch ${url}`);
  });
  vi.stubGlobal('fetch', fetchMock);
  return fetchMock;
}

afterEach(() => {
  cleanup();
  localStorage.clear();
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
  await showOptions();
  await user.type(screen.getByLabelText('Worktree name'), 'task');
  await user.type(screen.getByLabelText('What do you want to do?'), 'Fix the tests.{Enter}Keep $(literal syntax).');
  expect(posted).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(posted).toMatchObject({ agent: {
    provider: 'claude', taskDescription: 'Fix the tests.\nKeep $(literal syntax).',
  } }));
  await waitFor(() => expect(navigateMock).toHaveBeenCalledWith({
    to: '/',
    state: { backgroundPath: '/repo/.worktrees/task' },
  }));
  expect(navigateMock).toHaveBeenCalledTimes(1);
});

// @spec WEB-7.6: The bundled web client shall expose an "Add worktree" entry point on its root page that routes to `/new`. `/new` shall render a form containing (a) a project picker populated from `GET /repos` (hidden when only one repo is tracked), (b) a worktree-name field that may be left blank for the host to fill in, (c) a branch-name field defaulting to mirror the worktree-name field until the user types a differing branch name. Both name fields shall sanitize input live to the same allowed set as the native sheet (`A-Z a-z 0-9 . _ - /`, consecutive disallowed chars collapsing to a single `-`) and shall trim whitespace plus leading/trailing `-` / `.` at submit time. When creation succeeds with an initial prompt, the client shall return to the list or, at desktop width, leave the previous pane open. When creation succeeds without a prompt, the client shall navigate to `/session/<sessionName>`. If creation fails, then the client shall display the server error inline.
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

  const repo = await screen.findByLabelText('Project') as HTMLSelectElement;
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
      state: { openedPath: '/repo/beta/.worktrees/my-feature/foo-x' },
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
  await showOptions();
  await user.type(screen.getByLabelText('Worktree name'), 'task');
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
  await showOptions();
  await user.type(screen.getByLabelText('Worktree name'), 'new');
  await user.type(screen.getByLabelText('What do you want to do?'), ' {Enter} ');
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(navigateMock).toHaveBeenCalledWith({ to: '/session/$name', params: { name: 'new' }, state: { openedPath: '/repo/.worktrees/new' } }));
});

test('new worktree form hides repository picker when only one repo exists', async () => {
  installFetch({
    repos: [{ path: '/repo/alpha', displayName: 'alpha' }],
    post: async () => jsonResponse({ sessionName: 'graftty-one', worktreePath: '/repo/alpha/.worktrees/one' }),
  });

  render(<NewWorktreePage />);

  await showOptions();
  expect(screen.getByLabelText('Worktree name')).toBeTruthy();
  expect(screen.queryByLabelText('Project')).toBeNull();
});

test('new worktree form renders server errors inline', async () => {
  const user = userEvent.setup();
  installFetch({
    repos: [{ path: '/repo/alpha', displayName: 'alpha' }],
    post: async () => jsonResponse({ error: 'fatal: branch already exists' }, 409),
  });

  render(<NewWorktreePage />);

  await showOptions();
  await user.type(screen.getByLabelText('Worktree name'), 'feature-x');
  await user.click(screen.getByRole('button', { name: 'Create' }));

  expect(await screen.findByText('fatal: branch already exists')).toBeTruthy();
  expect(navigateMock).not.toHaveBeenCalled();
});

// @spec WEB-7.11: While `/new` is creating a new branch and the selected repository's default checkout is behind its origin default branch, the web client shall offer to pull the default checkout and hold back `POST /worktrees`; accepting the offer shall call `POST /repos/default-branch/pull` with `{repoPath}` and shall leave worktree creation pending until the user submits again after the pull succeeds.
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
  expect((screen.getByRole('button', { name: 'Create' }) as HTMLButtonElement).disabled).toBe(true);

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
      state: { backgroundPath: '/repo/alpha/.worktrees/feature-x' },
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
  expect((screen.getByRole('button', { name: 'Create' }) as HTMLButtonElement).disabled).toBe(true);

  expect(await screen.findByText(/main is 1 commit behind origin\/main/)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Create Anyway' }));

  await waitFor(() => {
    expect(navigateMock).toHaveBeenCalledWith({
      to: '/session/$name',
      params: { name: 'graftty-create-anyway' },
      state: { openedPath: '/repo/alpha/.worktrees/feature-y' },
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

// @spec WEB-7.20: When the web client opens the Add Worktree form, the application shall put the keyboard in the task, fold the project, names and branch under Worktree options with a summary, and create the worktree on Command-Return.
test('starts on the task and leaves the name to the host', async () => {
  const posted: Record<string, unknown>[] = [];
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }], post: async (init) => {
    posted.push(JSON.parse(String(init?.body)));
    return jsonResponse({ sessionName: 's', worktreePath: '/repo/.worktrees/harvest-map' });
  } });
  render(<NewWorktreePage />);
  expect(await screen.findByRole('heading', { name: 'Add Worktree to orchard' })).toBeTruthy();
  const task = screen.getByLabelText('What do you want to do?');
  expect(document.activeElement).toBe(task);
  expect(screen.queryByLabelText('Worktree name')).toBeNull();
  expect(screen.getByRole('button', { name: 'Worktree options' }).textContent).toContain('Auto name · New branch');
  fireEvent.change(task, { target: { value: 'Draw a harvest map' } });
  fireEvent.keyDown(task, { key: 'Enter', metaKey: true });
  await waitFor(() => expect(posted).toEqual([{ repoPath: '/repo', worktreeName: '', branchName: '', agent: { taskDescription: 'Draw a harvest map' } }]));
});

// @spec WEB-7.21: When a person chooses an existing branch in the web client, the application shall list the repository's branches with a filter, refuse those that a worktree already has open, and name the worktree after the branch unless the person has typed a name.
test('opens an existing branch', async () => {
  const user = userEvent.setup();
  const posted: Record<string, unknown>[] = [];
  const at = Date.now() / 1000 - 978_307_200;
  installFetch({
    repos: [{ path: '/repo', displayName: 'orchard' }],
    details: { branches: [
      { name: 'main', source: 'local', lastCommitDate: at, mountedWorktreeID: '/code/orchard' },
      { name: 'fix/pears', source: 'remote_only', lastCommitDate: at - 7200, pullRequest: { number: 7, title: 'Pears' } },
      { name: 'plums', source: 'local', lastCommitDate: at - 90_000 },
    ] },
    post: async (init) => { posted.push(JSON.parse(String(init?.body))); return jsonResponse({ sessionName: 's', worktreePath: '/w' }); },
  });
  render(<NewWorktreePage />);
  await showOptions();
  await user.click(screen.getByRole('radio', { name: 'Existing branch' }));
  const main = await screen.findByRole('option', { name: /main/ }) as HTMLButtonElement;
  expect(main.disabled).toBe(true);
  expect(main.textContent).toContain('in worktree orchard');
  expect(screen.getByRole('option', { name: /pears/ }).textContent).toContain('#7 · Pears');
  expect((screen.getByRole('button', { name: 'Create' }) as HTMLButtonElement).disabled).toBe(true);
  await user.type(screen.getByLabelText('Filter branches'), 'pea');
  expect(screen.getAllByRole('option', { name: /pears|main|plums/ })).toHaveLength(1);
  expect((screen.getByLabelText('Worktree name') as HTMLInputElement).value).toBe('fix/pears');
  await user.click(screen.getByRole('radio', { name: 'New branch' }));
  expect((screen.getByLabelText('Branch') as HTMLInputElement).value).toBe('fix/pears');
  await user.click(screen.getByRole('radio', { name: 'Existing branch' }));
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(posted[0]).toMatchObject({ worktreeName: 'fix/pears', branchName: 'fix/pears', existing: true }));
});

test('keeps a typed name when a branch is chosen', async () => {
  const user = userEvent.setup();
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }], details: { branches: [{ name: 'plums', lastCommitDate: 1 }, { name: 'pears', lastCommitDate: 1 }] } });
  render(<NewWorktreePage />);
  await showOptions();
  const name = screen.getByLabelText('Worktree name') as HTMLInputElement;
  await user.type(name, 'review');
  await user.click(screen.getByRole('radio', { name: 'Existing branch' }));
  await user.click(await screen.findByRole('option', { name: /plums/ }));
  expect(name.value).toBe('review');
  await user.clear(name);
  await user.click(screen.getByRole('option', { name: /pears/ }));
  expect(name.value).toBe('pears');
});

// @spec WEB-7.22: When a person adds a worktree in the web client, the application shall name the host's default agent, offer the models the host reports for the chosen agent, and offer a shell with no agent.
test('offers agents, their models and a plain shell', async () => {
  const user = userEvent.setup();
  const posted: { agent: object }[] = [];
  installFetch({
    repos: [{ path: '/repo', displayName: 'orchard' }], details: { defaultAgentProvider: 'claude' }, models: ['large', 'small'],
    post: async (init) => { posted.push(JSON.parse(String(init?.body))); return jsonResponse({ error: 'try again' }, 409); },
  });
  render(<NewWorktreePage />);
  expect(await screen.findByRole('option', { name: 'Claude (default)' })).toBeTruthy();
  await screen.findByRole('option', { name: 'small' });
  await user.selectOptions(screen.getByLabelText('Model'), 'small');
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await screen.findByText('try again');
  expect(posted[0].agent).toEqual({ provider: 'claude', model: 'small', taskDescription: '' });

  await user.selectOptions(screen.getByLabelText('Agent'), 'shell');
  expect(screen.queryByLabelText('Model')).toBeNull();
  expect((screen.getByLabelText('What do you want to do?') as HTMLTextAreaElement).disabled).toBe(true);
  expect(screen.getByLabelText('Worktree name')).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(posted[1]?.agent).toEqual({ launchAgent: false, taskDescription: '' }));
});

test('starts on an installed agent when the host has no default', async () => {
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }], details: { installedAgents: ['claude'] } });
  render(<NewWorktreePage />);
  await waitFor(() => expect((screen.getByLabelText('Agent') as HTMLSelectElement).value).toBe('claude'));
});

test('sends attached files, and refuses more than the host takes', async () => {
  const posted: { agent: object }[] = [];
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }], post: async (init) => {
    posted.push(JSON.parse(String(init?.body)));
    return jsonResponse({ sessionName: 's', worktreePath: '/w' });
  } });
  const { container } = render(<NewWorktreePage />);
  await screen.findByRole('heading', { name: 'Add Worktree to orchard' });
  const field = container.querySelector('input[type="file"]')!;
  fireEvent.change(field, { target: { files: [new File(['hi'], 'notes.txt')] } });
  expect(await screen.findByRole('button', { name: 'Remove notes.txt' })).toBeTruthy();
  fireEvent.change(field, { target: { files: [new File([new Uint8Array(2.6 * 1024 * 1024)], 'big.bin')] } });
  expect(await screen.findByText('Attachments must total 2.5 MB or less.')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Create' }));
  await waitFor(() => expect(posted[0]?.agent).toEqual({ taskDescription: '', promptFiles: [{ name: 'notes.txt', data: 'aGk=' }] }));
  await waitFor(() => expect(navigateMock).toHaveBeenCalledWith({ to: '/', state: { backgroundPath: '/w' } }));
});

test('keeps every file added while others are still being read', async () => {
  const posted: { agent: { promptFiles?: { name: string }[] } }[] = [];
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }], post: async (init) => {
    posted.push(JSON.parse(String(init?.body)));
    return jsonResponse({ sessionName: 's', worktreePath: '/w' });
  } });
  // Each file is read only when the test says so.
  const reads: (() => void)[] = [];
  vi.stubGlobal('FileReader', class {
    result = 'data:,aGk=';
    onload?: () => void;
    readAsDataURL() { reads.push(() => this.onload?.()); }
  });
  const { container } = render(<NewWorktreePage />);
  await screen.findByRole('heading', { name: 'Add Worktree to orchard' });
  const field = container.querySelector('input[type="file"]')!;
  for (const name of ['first.txt', 'second.txt']) fireEvent.change(field, { target: { files: [new File(['hi'], name)] } });
  const create = screen.getByRole('button', { name: 'Create' }) as HTMLButtonElement;
  reads[1]();
  await screen.findByRole('button', { name: 'Remove second.txt' });
  expect(create.disabled).toBe(true);
  reads[0]();
  await screen.findByRole('button', { name: 'Remove first.txt' });
  fireEvent.click(create);
  await waitFor(() => expect(posted[0]?.agent.promptFiles?.map(({ name }) => name).sort()).toEqual(['first.txt', 'second.txt']));
});

test('Escape leaves the form as soon as it appears', async () => {
  installFetch({ repos: [{ path: '/repo', displayName: 'orchard' }] });
  const heading = () => screen.queryByRole('heading', { name: 'Add Worktree to orchard' });
  // Runs right after the commit that shows the form, before React's passive effects.
  const observer = new MutationObserver(() => {
    if (!heading()) return;
    observer.disconnect();
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
  });
  observer.observe(document.body, { childList: true, subtree: true, characterData: true });
  render(<NewWorktreePage />);
  await waitFor(() => expect(heading()).not.toBeNull());
  expect(navigateMock).toHaveBeenCalledWith({ to: '/' });
});
