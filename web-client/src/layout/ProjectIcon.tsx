import { createContext, useContext, useEffect, useState, type CSSProperties } from 'react';
import { worktreeCommand } from '../host';
import type { WorktreePanes } from '../paneTypes';
import { projectIDOf, type WebProject } from '../worktree/projects';

/** The page's projects, for the rows that show their project's icon. */
export const ProjectsContext = createContext<WebProject[]>([]);

export function useProjectOf(worktree: WorktreePanes): WebProject | undefined {
  const id = projectIDOf(worktree);
  return useContext(ProjectsContext).find((project) => project.memberIDs.includes(id));
}

/** `ProjectAccentColor.palette` on the host. */
const PALETTE = ['#bf5af2', '#ff9f0a', '#ff375f', '#30d158', '#98989d', '#40c8e0', '#0a84ff', '#5e5ce6'];

export const accentOf = (project: WebProject) =>
  (/^[0-9a-f]{6}$/i.test(project.accentHex ?? '') ? `#${project.accentHex}` : PALETTE[project.colorIndex]);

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

/** The project's picture, once the host has sent it. */
export function useProjectImage(project: WebProject | undefined): string | null {
  const { repositoryID, revision } = project?.icon ?? {};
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
  return revision && image?.revision === revision ? image.url : null;
}

/** A project's picture, or its initials. */
export function ProjectTile({ image, initials, accent }: { image: string | null; initials: string; accent: string }) {
  // A headless host sends the original file, which may be a format only macOS reads.
  const [unreadable, setUnreadable] = useState<string | null>(null);
  return (
    <span className="project-icon" style={{ '--project': accent } as CSSProperties}>
      {image && image !== unreadable ? <img src={image} alt="" onError={() => setUnreadable(image)} /> : initials}
    </span>
  );
}

export function ProjectIcon({ project }: { project: WebProject }) {
  return <ProjectTile image={useProjectImage(project)} initials={project.initials} accent={accentOf(project)} />;
}
