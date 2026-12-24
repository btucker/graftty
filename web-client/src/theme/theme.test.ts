import { afterEach, describe, expect, it, vi } from 'vitest';
import { applyTheme, terminalStyle, type HostTheme } from './theme';

const theme: HostTheme = {
  isDark: false, background: '#fafafa', foreground: '#111111', sidebar: '#eeeeee', selected: '#dddddd', raised: '#f0f0f0', code: '#e8e8e8',
  accent: '#0055cc', userBubble: '#0055cc', userBubbleText: '#ffffff',
  palette: Array.from({ length: 16 }, (_, index) => `#0000${index.toString(16).padStart(2, '0')}`), fontFamilies: ['Fira Code', 'A "B"'],
};

afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); vi.resetModules(); });

// @spec WEB-16.2: When the web client opens, the application shall paint its chrome, Chat and terminals in the host's theme, light or dark, and if the host has no theme, then it shall keep the client's own colours.
describe('the host’s theme', () => {
  it('colours the page', () => {
    const root = document.createElement('div');
    applyTheme(theme, root);
    expect(root.dataset.scheme).toBe('light');
    expect(root.style.getPropertyValue('--term-background')).toBe('#fafafa');
    expect(root.style.getPropertyValue('--surface')).toBe('#eeeeee');
  });

  it('colours terminals and sets their font', () => {
    const style = terminalStyle(theme);
    expect(style.theme).toMatchObject({ background: '#fafafa', cursor: '#111111', black: '#000000', brightBlack: '#000008', brightWhite: '#00000f' });
    expect(style.fontFamily.startsWith('"Fira Code", "A B", Menlo')).toBe(true);
  });

  it.each([
    ['has none', async () => new Response('', { status: 404 })],
    ['cannot be reached', async () => { throw new TypeError('offline'); }],
    ['never answers', (_: string, init?: RequestInit) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener('abort', () => reject(new DOMException('late', 'AbortError')));
    })],
  ])('leaves the client’s own colours when the host %s', async (_, fetch) => {
    vi.stubGlobal('fetch', fetch);
    const { hostTheme } = await import('./theme');
    vi.useFakeTimers();
    // Terminals wait for this answer before they open.
    const answer = hostTheme();
    await vi.advanceTimersByTimeAsync(5000);
    expect(await answer).toBeNull();
    expect(terminalStyle(null).theme).toEqual({ background: '#0d0d0d', foreground: '#e5e5e5' });
  });
});
