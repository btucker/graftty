import { createRouter, createRootRoute, createRoute } from '@tanstack/react-router';
import { RootLayout } from './routes/__root';
import { IndexPage } from './routes/index';
import { SessionPage } from './routes/session.$name';
import { NewWorktreePage } from './routes/new';
import { WorktreeDetailPage } from './routes/worktree.$path';

declare module '@tanstack/react-router' {
  interface HistoryState {
    /** A new worktree whose agent works on its own, so nothing opens it. */
    backgroundPath?: string;
    /** A new worktree to open once the host lists it. */
    openedPath?: string;
    /** The repository the Add Worktree form starts on. */
    repoPath?: string;
  }
}

const rootRoute = createRootRoute({ component: RootLayout });

const indexRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/',
  component: IndexPage,
});

const sessionRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/session/$name',
  component: SessionPage,
});

const newWorktreeRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/new',
  component: NewWorktreePage,
});

const worktreeRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/worktree/$path',
  component: WorktreeDetailPage,
});

const routeTree = rootRoute.addChildren([indexRoute, sessionRoute, newWorktreeRoute, worktreeRoute]);

export const router = createRouter({ routeTree });
