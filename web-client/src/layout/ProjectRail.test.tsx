import { afterEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import fixture from '../../../Tests/GrafttyProtocolTests/Fixtures/web-projects.json';
import type { WebProject } from '../worktree/projects';

const command = vi.hoisted(() => vi.fn(async (_: unknown): Promise<{ type: string; imageData?: string }> => ({ type: 'icon', imageData: 'AAAA' })));
vi.mock('../host', async (original) => ({ ...(await original<typeof import('../host')>()), worktreeCommand: command }));
import { ProjectRail } from './ProjectRail';

const projects: WebProject[] = fixture;
const show = async (onSelect = vi.fn(), revision = 'r1') => {
  const [app, ...others] = projects;
  const view = render(<ProjectRail projects={[{ ...app, icon: { ...app.icon!, revision } }, ...others]} selectedID={app.id} onSelect={onSelect}
    counts={(p) => (p.id === app.id ? { waiting: 120, working: 2 } : { waiting: 0, working: 0 })} />);
  await act(async () => {});
  return view;
};
const rail = () => screen.getByRole('navigation', { name: 'Projects' });
const handle = () => screen.getByRole('separator', { name: 'Project column width' });

afterEach(() => { cleanup(); localStorage.clear(); });

describe('ProjectRail', () => {
  // @spec WEB-14.2: While at desktop width, the web client shall show a project column left of the worktrees with each project's icon or initials, name, and counts of worktrees waiting for the person and agents working.
  it('shows icons, initials, names, reasons and counts', async () => {
    const onSelect = vi.fn();
    await show(onSelect);
    expect(command).toHaveBeenCalledWith({ type: 'project_icon', repositoryID: '/r/app', revision: 'r1' });
    expect(rail().querySelector('img')?.getAttribute('src')).toBe('data:image/png;base64,AAAA');
    expect(screen.getByText('SO')).toBeTruthy();
    expect(screen.getByText('Offline')).toBeTruthy();
    expect(screen.getByText('99+')).toBeTruthy();
    const app = screen.getByRole('button', { name: 'app, 120 waiting for you, 2 working' });
    expect(app.getAttribute('aria-current')).toBe('true');
    fireEvent.click(screen.getByRole('button', { name: /^solo · Offline/ }));
    expect(onSelect).toHaveBeenCalledWith(projects[1]);
  });

  it('asks again for an icon whose Mac could not be reached', async () => {
    vi.useFakeTimers();
    try {
      command.mockRejectedValueOnce(new Error('not connected'));
      await show(vi.fn(), 'late');
      expect(rail().querySelector('img')).toBeNull();
      await act(() => vi.advanceTimersByTimeAsync(10_000));
      expect(rail().querySelector('img')?.getAttribute('src')).toBe('data:image/png;base64,AAAA');
    } finally {
      vi.useRealTimers();
    }
  });

  it('shows the initials for an image the browser cannot read', async () => {
    await show();
    fireEvent.error(rail().querySelector('img')!);
    expect(rail().querySelector('img')).toBeNull();
    expect(screen.getByText('AP')).toBeTruthy();
  });

  // @spec WEB-14.3: When the person collapses the web project column with its button or by dragging it narrower than 112 points, the application shall keep only the icons and counts in a 64-point column, and shall keep the collapse and the expanded width between visits.
  it('collapses to icons and remembers it', async () => {
    const view = await show();
    fireEvent.click(screen.getByRole('button', { name: 'Collapse projects' }));
    expect(rail().style.width).toBe('64px');
    expect(screen.queryByText('app')).toBeNull();
    expect(screen.getByText('99+')).toBeTruthy();
    view.unmount();
    await show();
    expect(rail().style.width).toBe('64px');
    fireEvent.click(screen.getByRole('button', { name: 'Expand projects' }));
    expect(rail().style.width).toBe('196px');
  });

  it('resizes and collapses by drag or arrow key', async () => {
    await show();
    const drag = (to: number) => {
      fireEvent.pointerDown(handle(), { button: 0, clientX: 0 });
      fireEvent.pointerUp(handle(), { clientX: to });
    };
    drag(40);
    expect(rail().style.width).toBe('236px');
    drag(-118);
    expect(rail().style.width).toBe('128px');
    fireEvent.keyDown(handle(), { key: 'ArrowLeft' });
    expect(rail().style.width).toBe('64px');
    drag(20);
    expect(rail().style.width).toBe('64px');
    fireEvent.keyDown(handle(), { key: 'ArrowRight' });
    expect(rail().style.width).toBe('128px');
  });
});
