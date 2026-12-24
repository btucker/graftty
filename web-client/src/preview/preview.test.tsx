import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import wire from '../../../Tests/GrafttyProtocolTests/Fixtures/web-previews.json';
import { leaf, row } from '../testRows';
import { NeedsYouCard } from '../worktree/NeedsYouCard';
import { Workspace } from '../worktree/Workspace';
import { collectionsOf, type PreviewFile } from './previews';

vi.mock('../components/TerminalPane', () => ({ TerminalPane: () => <div data-testid="terminal" /> }));

const file = (id: string, filename: string, extra: Partial<PreviewFile> = {}): PreviewFile =>
  ({ id, filename, byteCount: 1, createdAt: 700000000, ...extra });

let files: PreviewFile[] = [];
let contents: Record<string, string | Uint8Array<ArrayBuffer>> = {};
let sent: { path: string; body: Record<string, string> }[] = [];
beforeEach(() => {
  files = []; contents = {}; sent = [];
  vi.stubGlobal('fetch', vi.fn(async (path: string, init: { body: string }) => {
    const body = JSON.parse(init.body) as Record<string, string>;
    sent.push({ path, body });
    if (path === '/host/previews') return new Response(JSON.stringify(files));
    if (path !== '/host/previews/read') return new Response(JSON.stringify({ type: 'ok' }));
    return body.id in contents ? new Response(contents[body.id])
      : new Response(JSON.stringify({ error: 'This file is no longer available.' }), { status: 404 });
  }));
});
afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals(); localStorage.clear(); });

const openPanel = async () => {
  render(<Workspace worktree={row('a')} focusedSession={null} onFocus={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Files' }));
  return within(await screen.findByRole('complementary', { name: 'Files' }));
};

it('groups files into the collections an agent shared, newest first, and sends what the host decodes', () => {
  const [html, log] = wire.files as PreviewFile[];
  expect(Object.keys(html)).toEqual(expect.arrayContaining(
    ['id', 'filename', 'byteCount', 'paneSessionName', 'previewGroupID', 'createdAt', 'contentRevision'] satisfies (keyof PreviewFile)[]));
  const pair = [file('1', 'a.md', { previewGroupID: 'g' }), file('2', 'b.md', { previewGroupID: 'g' })];
  expect(collectionsOf([...pair, html, log]).map(({ id, title }) => [id, title])).toEqual([
    [html.previewGroupID, 'plan.html'], ['g', 'a.md + 1 more'], [log.id, 'log.txt'],
  ]);
});

describe('Files panel', () => {
  // @spec WEB-11.6: When a person opens Files in the web client, the application shall list the worktree's shared files, newest first, show the newest, and refresh a shown file when its content changes.
  it('shows the newest file, opens another and follows a revision', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    files = [file('old', 'old.txt'), file('new', 'new.md', { createdAt: 700000100 })];
    contents = { old: 'old text', new: '# Fresh' };
    const panel = await openPanel();
    expect((await panel.findByRole('heading', { name: 'Fresh' })).tagName).toBe('H1');
    expect(sent.map(({ path, body }) => [path, Object.keys(body).sort()])).toEqual([
      ['/host/previews', Object.keys(wire.list).sort()], ['/host/previews/read', Object.keys(wire.read).sort()]]);
    expect(sent[1].body).toEqual({ worktreeID: '/r/a', id: 'new' });

    fireEvent.change(panel.getByRole('combobox', { name: 'Shared files' }), { target: { value: 'old' } });
    expect(await panel.findByText('old text')).toBeTruthy();

    contents.old = 'revised text';
    files = files.map((entry) => (entry.id === 'old' ? { ...entry, contentRevision: 1 } : entry));
    await act(() => vi.advanceTimersByTimeAsync(3000));
    expect(await panel.findByText('revised text')).toBeTruthy();
  });

  it('says when nothing is shared and when a file is gone', async () => {
    expect(await (await openPanel()).findByText('No agent has shared a file here yet.')).toBeTruthy();
    cleanup();
    localStorage.clear();
    files = [file('gone', 'gone.txt')];
    expect((await (await openPanel()).findByRole('alert')).textContent).toBe('This file is no longer available.');
  });

  it('reads a file again after a failure', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    files = [file('t', 'notes.txt')];
    const panel = await openPanel();
    expect(await panel.findByRole('alert')).toBeTruthy();
    contents = { t: 'back again' };
    await act(() => vi.advanceTimersByTimeAsync(3000));
    expect(await panel.findByText('back again')).toBeTruthy();
    expect(panel.queryByRole('alert')).toBeNull();
  });

  it('shows Markdown too long to format as plain text', async () => {
    files = [file('m', 'log.md')];
    contents = { m: `# Heading\n${'word '.repeat(60_000)}` };
    const panel = await openPanel();
    expect((await panel.findByText(/^# Heading/)).tagName).toBe('PRE');
    expect(panel.queryByRole('heading')).toBeNull();
  });
});

describe('untrusted content', () => {
  // @spec WEB-11.7: When the web client shows an HTML file, the application shall render it only inside the preview frame, sandboxed without the web client's origin, popups, forms or top navigation, and hand it the file once.
  it('hands HTML to a sandboxed frame and never puts it in the page', async () => {
    files = [file('h', 'Plan.HTML')];
    contents = { h: '<h1>Plan</h1><script>parent.stolen = 1</script>' };
    const panel = await openPanel();
    const frame = await panel.findByTitle('Plan.HTML') as HTMLIFrameElement;
    expect(frame.getAttribute('sandbox')).toBe('allow-scripts');
    expect(frame.getAttribute('src')).toBe('/preview-frame');
    expect(frame.hasAttribute('srcdoc')).toBe(false);
    const post = vi.fn();
    Object.defineProperty(frame, 'contentWindow', { value: { postMessage: post } });
    fireEvent.load(frame);
    fireEvent.load(frame);
    expect(post.mock.calls).toEqual([[contents.h, '*']]);
    expect(document.querySelector('.preview h1')).toBeNull();
  });

  // @spec WEB-11.11: If a shown HTML file takes the keyboard while the person has neither pointed at it nor tabbed into it, then the web client shall return the keyboard to where it was, and shall stop a file that keeps taking it.
  it('returns the keyboard when an HTML file takes it', async () => {
    vi.stubGlobal('matchMedia', () => ({ matches: true }));
    files = [file('h', 'plan.html')];
    contents = { h: '<input id="q"><script>q.focus()</script>' };
    const panel = await openPanel();
    const frame = await panel.findByTitle('plan.html') as HTMLIFrameElement;
    const typing = panel.getByRole('combobox', { name: 'Shared files' });
    const matches = vi.spyOn(frame, 'matches').mockReturnValue(false);
    const take = async () => {
      typing.focus(); frame.focus(); fireEvent.blur(window);
      // The browser undoes a focus change made while the frame is still taking focus.
      expect(document.activeElement).toBe(frame);
      await act(() => new Promise((resolve) => setTimeout(resolve, 5)));
      return document.activeElement;
    };
    expect(await take()).toBe(typing);
    matches.mockReturnValue(true);
    expect(await take()).toBe(frame);
    fireEvent.keyDown(typing, { key: 'a' });
    expect(await take()).toBe(typing);
    matches.mockReturnValue(false);
    fireEvent.keyDown(typing, { key: 'Tab' });
    expect(await take()).toBe(frame);

    fireEvent.keyDown(typing, { key: 'a' });
    for (let count = 0; count < 3; count += 1) expect(await take()).toBe(typing);
    expect(panel.queryByTitle('plan.html')).toBeNull();
    expect(panel.getByText(/kept taking the keyboard/)).toBeTruthy();
    expect(panel.getByRole('button', { name: 'Download' })).toBeTruthy();
  });

  it('guards the keyboard from the moment the frame appears', async () => {
    vi.stubGlobal('matchMedia', () => ({ matches: true }));
    files = [file('h', 'plan.html')];
    contents = { h: '<input autofocus>' };
    render(<Workspace worktree={row('a')} focusedSession={null} onFocus={vi.fn()} />);
    const button = screen.getByRole('button', { name: 'Files' });
    button.focus();
    // Runs right after React inserts the frame, before any effect it left for later.
    const taken = new Promise<void>((resolve) => {
      const observer = new MutationObserver(() => {
        const frame = document.querySelector('iframe');
        if (!frame) return;
        observer.disconnect();
        frame.focus();
        fireEvent.blur(window);
        resolve();
      });
      observer.observe(document.body, { childList: true, subtree: true });
    });
    fireEvent.click(button);
    await taken;
    expect(document.activeElement?.tagName).toBe('IFRAME');
    await waitFor(() => expect(document.activeElement).toBe(button));
  });

  // @spec WEB-11.8: When the web client shows a Markdown file, the application shall ignore its raw HTML, load no image that is not embedded in it, and open only absolute web links, in a new tab.
  it('renders Markdown without raw HTML, host requests or in-app links', async () => {
    files = [file('m', 'notes.md')];
    contents = { m: '<b id="raw">x</b>\n\n![a](/sessions) ![b](data:image/png;base64,AAAA) [web](https://example.com) [app](/worktree/x) [js](javascript:alert(1))' };
    const panel = await openPanel();
    const web = await panel.findByRole('link', { name: 'web' });
    expect([web.getAttribute('target'), web.getAttribute('rel')]).toEqual(['_blank', 'noreferrer']);
    expect(panel.getAllByRole('link')).toEqual([web]);
    expect(document.getElementById('raw')).toBeNull();
    expect([...document.querySelectorAll('.preview img')].map((image) => image.getAttribute('src'))).toEqual(['data:image/png;base64,AAAA']);
  });

  // @spec WEB-11.9: When the web client shows an image, text or other file, the application shall show an image as an embedded image and text as plain text, and shall offer every file as a download that the browser does not render.
  it('embeds images, shows text and offers a download of anything else', async () => {
    const blobs: Blob[] = [];
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL: (blob: Blob) => { blobs.push(blob); return 'blob:x'; }, revokeObjectURL: vi.fn() }));
    vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
    files = [file('b', 'app.zip'), file('t', 'page.xhtml.txt'), file('s', 'chart.svg')];
    contents = { b: new Uint8Array([80, 75, 0, 1]), t: '<i>plain</i>', s: '<svg/>' };
    const panel = await openPanel();
    const select = await panel.findByRole('combobox', { name: 'Shared files' });
    fireEvent.change(select, { target: { value: 's' } });
    expect((await panel.findByRole('img', { name: 'chart.svg' })).getAttribute('src')).toMatch(/^data:image\/svg\+xml;base64,/);
    fireEvent.change(select, { target: { value: 't' } });
    expect(await panel.findByText('<i>plain</i>')).toBeTruthy();
    fireEvent.change(select, { target: { value: 'b' } });
    expect(await panel.findByText('This file has no preview. Download it to open it.')).toBeTruthy();
    fireEvent.click(panel.getByRole('button', { name: 'Download' }));
    expect(blobs.map((blob) => blob.type)).toEqual(['application/octet-stream']);
  });
});

describe('a question that names files', () => {
  const asking = (questionPreviewID?: string, named: string[] = ['src/Parser.swift', 'docs/plan.md'], timestamp = 5) => row('a', {
    layout: leaf('s1'),
    sidebar: { unseenAgentStop: { agentName: 'Claude', timestamp, ...(questionPreviewID ? { questionPreviewID } : {}),
      recap: { title: 't', completed: 'c', next: '', need: 'Ship now?', files: named } } },
  });

  // @spec WEB-11.10: While an agent's question names files or has a linked document, the web client shall offer to open them beside the question, and shall say which named file the host could not share.
  it('opens the named file from the collection linked to the question', async () => {
    files = [file('1', 'Parser.swift', { previewGroupID: 'q' }), file('2', 'plan.md', { previewGroupID: 'q' }), file('3', 'plan.md', { previewGroupID: 'later' })];
    contents = { 1: 'struct Parser', 2: '# The plan', 3: '# Another plan' };
    render(<NeedsYouCard worktree={asking('q')} onOpen={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: 'plan.md' }));
    const dialog = within(await screen.findByRole('dialog', { name: 'Ship now?' }));
    expect(await dialog.findByRole('heading', { name: 'The plan' })).toBeTruthy();
    fireEvent.click(dialog.getByRole('tab', { name: 'Parser.swift' }));
    expect(await dialog.findByText('struct Parser')).toBeTruthy();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('names the file the host could not share', async () => {
    files = [file('2', 'plan.md', { previewGroupID: 'q' })];
    contents = { 2: '# The plan' };
    render(<NeedsYouCard worktree={asking('q')} onOpen={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: 'Parser.swift' }));
    const dialog = within(await screen.findByRole('dialog'));
    expect((await dialog.findByRole('status')).textContent).toBe('Not available: Parser.swift');
    expect(await dialog.findByRole('heading', { name: 'The plan' })).toBeTruthy();
  });

  it('says when the linked document is no longer shared', async () => {
    render(<NeedsYouCard worktree={asking('q', [])} onOpen={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: 'Read more' }));
    expect((await within(await screen.findByRole('dialog')).findByRole('status')).textContent).toBe('This document is no longer available.');
  });

  it('closes the document when another question replaces this one', async () => {
    files = [file('2', 'plan.md', { previewGroupID: 'q' })];
    contents = { 2: '# The plan' };
    const { rerender } = render(<NeedsYouCard worktree={asking('q')} onOpen={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: 'plan.md' }));
    expect(await screen.findByRole('heading', { name: 'The plan' })).toBeTruthy();
    rerender(<NeedsYouCard worktree={asking('q2', ['other.md'], 6)} onOpen={vi.fn()} />);
    expect(screen.getByRole('button', { name: 'other.md' })).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('offers a linked document when the question names no file, and nothing without either', async () => {
    const { rerender } = render(<NeedsYouCard worktree={asking('q', [])} onOpen={vi.fn()} />);
    expect(screen.getByRole('button', { name: 'Read more' })).toBeTruthy();
    rerender(<NeedsYouCard worktree={asking(undefined, [])} onOpen={vi.fn()} />);
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Read more' })).toBeNull());
  });
});

// @spec WEB-11.12: While a worktree is on another Mac, the web client shall not offer its shared files, and shall name the files of its agent's question and the Mac they are on.
describe('a worktree on another Mac', () => {
  const origin = { deviceID: { value: 'studio' }, deviceLabel: 'Studio', relayDepth: 1 };

  it('offers no Files panel, even one left open', () => {
    localStorage.setItem('graftty.workspace./r/a', JSON.stringify({ files: true }));
    render(<Workspace worktree={row('a', { origin })} focusedSession={null} onFocus={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Files' })).toBeNull();
    expect(screen.queryByRole('complementary', { name: 'Files' })).toBeNull();
    expect(sent.filter(({ path }) => path.startsWith('/host/previews'))).toEqual([]);
  });

  it('says where the files of a question are', () => {
    const files = { questionPreviewID: 'g', recap: { title: 't', completed: 'c', next: '', need: 'Ship?', files: ['docs/a.md', 'b.md'] } };
    const card = (stop: object) => <NeedsYouCard onOpen={vi.fn()} worktree={row('a', {
      origin, sidebar: { id: 'a', projectID: 'p', unseenAgentStop: { agentName: 'Claude', timestamp: 1, ...files, ...stop } } })} />;
    const { rerender } = render(card({}));
    expect(screen.getByText('Open a.md, b.md on Studio.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'a.md' })).toBeNull();
    rerender(card({ recap: { ...files.recap, files: undefined } }));
    expect(screen.getByText('Open the document on Studio.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Read more' })).toBeNull();
  });
});
