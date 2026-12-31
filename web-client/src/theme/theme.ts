import { hostFetch } from '../browserApproval';
/** `WebTheme` on the host. Colours are `#rrggbb`. */
export interface HostTheme {
  isDark: boolean;
  background: string; foreground: string; sidebar: string; selected: string; raised: string; code: string;
  accent: string; userBubble: string; userBubbleText: string;
  /** The 16 ANSI colours, or none. */
  palette: string[];
  fontFamilies: string[];
}

const ANSI = ['black', 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white'];
const FONTS = 'Menlo, Consolas, "DejaVu Sans Mono", "Courier New", monospace';

/** How a terminal looks. The defaults are for a host that has no Ghostty. */
export function terminalStyle(theme: HostTheme | null) {
  const names = [...ANSI, ...ANSI.map((name) => `bright${name[0].toUpperCase()}${name.slice(1)}`)];
  return {
    fontFamily: [...(theme?.fontFamilies ?? []).map((name) => `"${name.replace(/["\\]/g, '')}"`), FONTS].join(', '),
    theme: {
      background: theme?.background ?? '#0d0d0d',
      foreground: theme?.foreground ?? '#e5e5e5',
      ...(theme ? { cursor: theme.foreground } : {}),
      ...Object.fromEntries((theme?.palette ?? []).map((color, index) => [names[index], color])),
    },
  };
}

/** Paints the page in the host's colours. `styles.css` derives the rest from these. */
export function applyTheme(theme: HostTheme, root: HTMLElement = document.documentElement): void {
  root.dataset.scheme = theme.isDark ? 'dark' : 'light';
  const colors = {
    'term-background': theme.background, 'term-foreground': theme.foreground, surface: theme.sidebar, 'selected-row': theme.selected,
    raised: theme.raised, code: theme.code, accent: theme.accent, 'user-bubble': theme.userBubble, 'user-bubble-text': theme.userBubbleText,
  };
  root.style.setProperty('--mono', terminalStyle(theme).fontFamily);
  for (const [name, color] of Object.entries(colors)) root.style.setProperty(`--${name}`, color);
}

/** Terminals wait for the theme before they open, so a host that does not answer must not hold them. */
const PATIENCE_MS = 3000;

let current: Promise<HostTheme | null> | undefined;

/** The host's theme, asked for once per visit. Without one the page keeps its own colours. */
export function hostTheme(): Promise<HostTheme | null> {
  current ??= (async () => {
    const limit = new AbortController();
    setTimeout(() => limit.abort(), PATIENCE_MS);
    const reply = await hostFetch('/theme', { signal: limit.signal });
    return reply.ok ? await reply.json() as HostTheme : null;
  })().catch(() => null);
  return current;
}
