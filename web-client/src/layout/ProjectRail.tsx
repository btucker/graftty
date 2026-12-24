import { useEffect, useState, type CSSProperties } from 'react';
import { worktreeCommand } from '../host';
import { ResizeHandle } from '../worktree/ResizeHandle';
import type { WebProject } from '../worktree/projects';

/** `SidebarLayoutPolicy` on the host. */
const RAIL = { min: 128, max: 280, initial: 196, collapsed: 64, collapseBelow: 112, step: 20 };
const RAIL_KEY = 'graftty.projectRail';
/** `ProjectAccentColor.palette` on the host. */
const PALETTE = ['#bf5af2', '#ff9f0a', '#ff375f', '#30d158', '#98989d', '#40c8e0', '#0a84ff', '#5e5ce6'];

interface RailSize { width: number; collapsed: boolean }

function savedSize(): RailSize {
  try {
    const saved = JSON.parse(localStorage.getItem(RAIL_KEY) ?? '{}') as Partial<RailSize> | null;
    const width = typeof saved?.width === 'number' ? Math.min(RAIL.max, Math.max(RAIL.min, saved.width)) : RAIL.initial;
    return { width, collapsed: saved?.collapsed === true };
  } catch { return { width: RAIL.initial, collapsed: false }; }
}

const ICON_RETRY_MS = 10_000;

// A revision names its content, so one request per revision is enough.
const icons = new Map<string, Promise<string | null>>();

function loadIcon(repositoryID: string, revision: string): Promise<string | null> {
  const cached = icons.get(revision);
  if (cached) return cached;
  const load = worktreeCommand({ type: 'project_icon', repositoryID, revision })
    // Browsers read the real image format from the bytes.
    .then((reply) => (reply.imageData ? `data:image/png;base64,${reply.imageData}` : null))
    .catch(() => null)
    .then((url) => { if (!url) icons.delete(revision); return url; });
  icons.set(revision, load);
  return load;
}

function ProjectIcon({ project }: { project: WebProject }) {
  const { repositoryID, revision } = project.icon ?? {};
  const [image, setImage] = useState<{ revision: string; url: string } | null>(null);
  useEffect(() => {
    if (!repositoryID || !revision) return;
    let current = true;
    let retry: ReturnType<typeof setTimeout> | undefined;
    const load = () => void loadIcon(repositoryID, revision).then((url) => {
      if (!current) return;
      if (url) setImage({ revision, url });
      else retry = setTimeout(load, ICON_RETRY_MS); // The project's Mac may be away.
    });
    load();
    return () => { current = false; clearTimeout(retry); };
  }, [repositoryID, revision]);
  const accent = /^[0-9a-f]{6}$/i.test(project.accentHex ?? '') ? `#${project.accentHex}` : PALETTE[project.colorIndex];
  return (
    <span className="project-icon" style={{ '--project': accent } as CSSProperties}>
      {revision && image?.revision === revision
        // A headless host sends the original file, which may be a format only macOS reads.
        ? <img src={image.url} alt="" onError={() => setImage(null)} />
        : project.initials}
    </span>
  );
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
    try { localStorage.setItem(RAIL_KEY, JSON.stringify(size)); } catch { /* Private browsing: the size lasts for this visit. */ }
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
              onClick={() => resize({ width, collapsed: !collapsed })}>{collapsed ? '›' : '‹'}</button>
      <ResizeHandle label="Project column width" direction="horizontal" value={shownWidth} min={RAIL.collapsed} max={RAIL.max}
                    // One key press opens a collapsed column at its narrowest width.
                    step={collapsed ? RAIL.min - RAIL.collapsed : RAIL.step} pixels={() => 1} style={{ top: 0, bottom: 0, left: '100%' }}
                    onChange={(next) => resize(next < RAIL.collapseBelow
                      ? { width, collapsed: true } : { width: Math.max(RAIL.min, next), collapsed: false })} />
    </nav>
  );
}
