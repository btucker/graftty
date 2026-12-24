import { afterEach, expect, it, vi } from 'vitest';
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import { ProjectsContext } from '../layout/ProjectIcon';
import { Sidebar } from '../layout/Sidebar';
import { agent, leaf, row } from '../testRows';
import type { WorktreePanes } from '../paneTypes';
import { projectIDOf, type WebProject } from './projects';
import { Workspace } from './Workspace';

vi.mock('../components/TerminalPane', () => ({ TerminalPane: () => null }));

afterEach(() => { cleanup(); localStorage.clear(); });

const project = (wt: WorktreePanes, accentHex: string): WebProject =>
  ({ id: 'p', name: 'Orchard', initials: 'OR', accentHex, colorIndex: 0, memberIDs: [projectIDOf(wt)], isOnSeveralHosts: false });
const main = row('main', { isMainCheckout: true });
const open = (accentHex: string) => render(
  <ProjectsContext.Provider value={[project(main, accentHex)]}><Workspace worktree={main} focusedSession={null} onFocus={() => {}} /></ProjectsContext.Provider>);

// @spec WEB-16.3: While a worktree is open, the web client shall wash its header and the columns on its right with the predominant hue of its drawing, emoji or project icon, and shall leave them plain when that picture has no hue.
it('washes the header with the hue of the main checkout’s project', async () => {
  const { container } = open('dc2828');
  await waitFor(() => expect(container.querySelector('.wash')).toBeTruthy());
  expect(container.querySelector<HTMLElement>('.workspace')!.style.getPropertyValue('--wash')).toMatch(/^oklch\(0\.62 0\.16 2\d\.\d\)$/);
  expect(container.querySelector('.workspace-header .project-icon')!.textContent).toBe('OR');
});

it('leaves the header plain for a gray icon', async () => {
  const { container } = open('808080');
  await Promise.resolve();
  expect(container.querySelector('.wash')).toBeNull();
});

const list = (...worktrees: WorktreePanes[]) => render(
  <Sidebar groups={[{ key: 'r', repoDisplayName: 'r', host: null, worktrees }]} selectedPath="/r/kept" focusedSessionName={null}
           onSelectWorktree={() => {}} onSelectPane={() => {}} />);

// @spec WEB-16.4: While worktrees are pinned, the web client shall show them as tiles on a shelf with their picture, name and a mark for one that works or waits, and shall list the open one's panes below the shelf.
it('shows pinned worktrees as tiles', () => {
  const { container } = list(row('kept', { layout: leaf('s1', { title: 'npm test', isBusy: true }), sidebar: { isPinned: true } }));
  const tile = within(container.querySelector<HTMLElement>('.shelf')!).getByRole('button', { name: /^kept/ });
  expect(tile.getAttribute('aria-current')).toBe('true');
  expect(tile.title).toContain('Working · npm test');
  expect(tile.querySelector('.dot')!.getAttribute('data-kind')).toBe('working');
  expect(screen.getByRole('button', { name: 'npm test' }).closest('.shelf')).toBeNull();
});

// @spec WEB-16.5: While several agents run in a worktree, the web client shall show their providers' marks on its row and ring those that work or wait for the person.
it('shows who works in a worktree with several agents', () => {
  const layout = { kind: 'split', direction: 'horizontal', ratio: 0.5, left: leaf('s-one', { isBusy: true }), right: leaf('s-two') } as const;
  list(row('a', { layout, agents: [agent('one'), agent('two')] }), row('b', { layout: leaf('s-one'), agents: [agent('one')] }));
  const logos = screen.getAllByRole('img', { name: /agents$/ });
  expect(logos.map((logo) => logo.getAttribute('aria-label'))).toEqual(['2 agents']);
  expect([...logos[0].children].map((logo) => logo.getAttribute('data-status'))).toEqual(['working', null]);
});
