import { useEffect, useState } from 'react';
import { worktreeCommand } from '../host';
import { accentOf, ProjectTile, useProjectImage, useProjectOf } from '../layout/ProjectIcon';
import type { WorktreePanes } from '../paneTypes';
import { Icon } from '../theme/Icon';

/** `WorktreeDrawingSVG.palette` for a worktree's hue. */
function palette(hue: number): Record<string, string> {
  const accent = (hue + 40) % 360;
  return {
    primary: `oklch(0.6 0.15 ${hue})`, 'primary-light': `oklch(0.88 0.06 ${hue})`, 'primary-dark': `oklch(0.42 0.12 ${hue})`,
    accent: `oklch(0.74 0.16 ${accent})`, 'accent-light': `oklch(0.9 0.08 ${accent})`, ink: '#24242c',
  };
}

/** The drawing as an image URL. An image cannot run script or load anything, whatever the SVG holds. */
export function drawingURL(svg: string, hue: number): string {
  const colors = palette(hue);
  const painted = svg.replace(/(fill|stroke|stop-color)=(["'])([a-z-]+)\2/g,
    (whole, attribute: string, quote: string, token: string) => (colors[token] ? `${attribute}=${quote}${colors[token]}${quote}` : whole));
  const standalone = /<svg[^>]*\sxmlns=/.test(painted) ? painted : painted.replace('<svg', '<svg xmlns="http://www.w3.org/2000/svg"');
  return `data:image/svg+xml,${encodeURIComponent(standalone)}`;
}

// A revision names its content, so one request per revision is enough.
const drawings = new Map<string, Promise<string | null>>();

function loadDrawing(worktreeID: string, revision: string): Promise<string | null> {
  const cached = drawings.get(revision);
  if (cached) return cached;
  const load = worktreeCommand({ type: 'worktree_icon', worktreeID, revision, preferSVG: true }).then((reply) => {
    if (reply.svg !== undefined && reply.hue !== undefined) return drawingURL(reply.svg, reply.hue);
    return reply.imageData ? `data:image/png;base64,${reply.imageData}` : null;
  }).catch(() => { drawings.delete(revision); return null; });
  drawings.set(revision, load);
  return load;
}

/** What stands for a worktree: its drawing, its emoji, or its project for the main checkout. */
export type Glyph =
  | { kind: 'drawing'; image: string }
  | { kind: 'emoji'; emoji: string }
  | { kind: 'project'; image: string | null; initials: string; accent: string };

export function useGlyph(worktree: WorktreePanes): Glyph | null {
  const { path, isMainCheckout, sidebar } = worktree;
  const revision = isMainCheckout || (sidebar?.emojiChosenByUser && sidebar.emoji) ? undefined : sidebar?.drawingRevision;
  const [drawing, setDrawing] = useState<{ revision: string; url: string } | null>(null);
  useEffect(() => {
    if (!revision) return;
    let current = true;
    void loadDrawing(path, revision).then((url) => { if (current && url) setDrawing({ revision, url }); });
    return () => { current = false; };
  }, [path, revision]);
  const owner = useProjectOf(worktree);
  const project = isMainCheckout ? owner : undefined;
  const image = useProjectImage(project);
  if (project) return { kind: 'project', image, initials: project.initials, accent: accentOf(project) };
  if (revision && drawing?.revision === revision) return { kind: 'drawing', image: drawing.url };
  return !isMainCheckout && sidebar?.emoji ? { kind: 'emoji', emoji: sidebar.emoji } : null;
}

export function GlyphView({ glyph }: { glyph: Glyph }) {
  if (glyph.kind === 'emoji') return <>{glyph.emoji}</>;
  if (glyph.kind === 'drawing') return <img src={glyph.image} alt="" />;
  return <ProjectTile image={glyph.image} initials={glyph.initials} accent={glyph.accent} />;
}

export function WorktreeIcon({ glyph }: { glyph: Glyph | null }) {
  return <span className="wt-icon" aria-hidden="true">{glyph ? <GlyphView glyph={glyph} /> : <Icon name="branch" size={18} />}</span>;
}
