import { useEffect, useState, type CSSProperties } from 'react';
import { dominantHue, hueOfEmoji, hueOfImage } from '../theme/hue';
import { GlyphView, useGlyph, type Glyph } from './WorktreeIcon';
import type { WorktreePanes } from '../paneTypes';

export interface Wash {
  glyph: Glyph | null;
  /** The CSS variables a washed element needs. Without a hue, `styles.css` leaves the element plain. */
  style: CSSProperties | undefined;
}

/** What a glyph is painted from: the same value always gives the same hue. */
function sourceOf(glyph: Glyph): string {
  switch (glyph.kind) {
    case 'drawing': return glyph.image;
    case 'emoji': return glyph.emoji;
    case 'project': return glyph.image ?? glyph.accent;
  }
}

function hueOf(glyph: Glyph): Promise<number | null> {
  if (glyph.kind === 'emoji') return hueOfEmoji(glyph.emoji);
  if (glyph.image) return hueOfImage(glyph.image);
  return Promise.resolve(glyph.kind === 'project' ? dominantHue([...channels(glyph.accent), 255]) : null);
}

const channels = (hex: string) => [1, 3, 5].map((start) => parseInt(hex.slice(start, start + 2), 16));

/** The colours a worktree lends to what surrounds it, taken from its picture as the Mac does. */
export function useWash(worktree: WorktreePanes): Wash {
  const glyph = useGlyph(worktree);
  const key = glyph && sourceOf(glyph);
  const [found, setFound] = useState<{ key: string; hue: number | null } | null>(null);
  useEffect(() => {
    if (!glyph || !key) return;
    let current = true;
    void hueOf(glyph).then((value) => { if (current) setFound({ key, hue: value }); });
    return () => { current = false; };
  // The key names the glyph's content; the object itself is new on every poll.
  }, [key]);
  const hue = found && found.key === key ? found.hue : null;
  return {
    glyph,
    style: hue === null ? undefined
      : { '--wash': `oklch(0.62 0.16 ${hue.toFixed(1)})`, '--wash-accent': `oklch(0.72 0.15 ${((hue + 40) % 360).toFixed(1)})` } as CSSProperties,
  };
}

/** The band of colour behind a worktree's header, and behind the panes' own headers when there are several. */
export function HeaderWash({ wash, split = false }: { wash: Wash; split?: boolean }) {
  if (!wash.style) return null;
  return (
    <div className="wash" data-split={split} aria-hidden="true">
      {wash.glyph ? <div className="wash-smear"><GlyphView glyph={wash.glyph} /></div> : null}
      <div className="wash-color" />
    </div>
  );
}

/** The large tilted picture below the header. It sits at the edge of the first column on the right. */
export function Watermark({ glyph }: { glyph: Glyph | null }) {
  return <div className="watermark" aria-hidden="true">{glyph ? <div><GlyphView glyph={glyph} /></div> : null}</div>;
}
