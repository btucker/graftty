import { preferences } from '../preferences';
import { useState } from 'react';
import { Icon } from '../theme/Icon';
import { ResizeHandle } from '../worktree/ResizeHandle';
import type { WebProject } from '../worktree/projects';
import { ProjectIcon } from './ProjectIcon';

/** `SidebarLayoutPolicy` on the host. */
const RAIL = { min: 128, max: 280, initial: 196, collapsed: 64, collapseBelow: 112, step: 20 };
const RAIL_KEY = 'graftty.projectRail';
interface RailSize { width: number; collapsed: boolean }

function savedSize(): RailSize {
  try {
    const saved = JSON.parse(preferences().getItem(RAIL_KEY) ?? '{}') as Partial<RailSize> | null;
    const width = typeof saved?.width === 'number' ? Math.min(RAIL.max, Math.max(RAIL.min, saved.width)) : RAIL.initial;
    return { width, collapsed: saved?.collapsed === true };
  } catch { return { width: RAIL.initial, collapsed: false }; }
}

function Badge({ count, kind }: { count: number; kind: 'waiting' | 'working' }) {
  return count > 0 ? <span className="project-badge" data-kind={kind}>{count > 99 ? '99+' : count}</span> : null;
}

export function ProjectRail({ projects, counts, selectedID, onSelect }: {
  projects: WebProject[];
  counts: (project: WebProject) => { waiting: number; working: number };
  selectedID: string | null;
  onSelect: (project: WebProject) => void;
}) {
  const [{ width, collapsed }, setSize] = useState(savedSize);
  const resize = (size: RailSize) => {
    setSize(size);
    try { preferences().setItem(RAIL_KEY, JSON.stringify(size)); } catch { /* Private browsing: the size lasts for this visit. */ }
  };
  const shownWidth = collapsed ? RAIL.collapsed : width;
  const toggle = collapsed ? 'Expand projects' : 'Collapse projects';
  return (
    <nav className="project-rail" aria-label="Projects" data-collapsed={collapsed} data-narrow={collapsed || width < 160} style={{ width: shownWidth }}>
      {collapsed ? null : <h2>Projects</h2>}
      <div className="project-list">
        {projects.map((project) => {
          const { waiting, working } = counts(project);
          const status = project.status ? ` · ${project.status}` : '';
          return (
            <button key={project.id} type="button" className="project-row" aria-current={project.id === selectedID}
                    title={`${project.name}${status}`}
                    aria-label={`${project.name}${status}, ${waiting} waiting for you, ${working} working`}
                    onClick={() => onSelect(project)}>
              <ProjectIcon project={project} />
              {collapsed ? null : (
                <span className="project-name">
                  <span>{project.name}</span>
                  {project.status ? <small>{project.status}</small> : null}
                </span>
              )}
              <Badge kind="working" count={working} />
              <Badge kind="waiting" count={waiting} />
            </button>
          );
        })}
      </div>
      <button type="button" className="icon-button project-toggle" aria-label={toggle} title={toggle} aria-expanded={!collapsed}
              onClick={() => resize({ width, collapsed: !collapsed })}><Icon name={collapsed ? 'right' : 'left'} /></button>
      <ResizeHandle label="Project column width" direction="horizontal" value={shownWidth} min={RAIL.collapsed} max={RAIL.max}
                    // One key press opens a collapsed column at its narrowest width.
                    step={collapsed ? RAIL.min - RAIL.collapsed : RAIL.step} pixels={() => 1} style={{ top: 0, bottom: 0, left: '100%' }}
                    onChange={(next) => resize(next < RAIL.collapseBelow
                      ? { width, collapsed: true } : { width: Math.max(RAIL.min, next), collapsed: false })} />
    </nav>
  );
}
