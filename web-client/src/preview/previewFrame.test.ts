// @vitest-environment node
import { readFileSync } from 'node:fs';
// @ts-expect-error -- jsdom has no types here.
import { JSDOM } from 'jsdom';
import { expect, it } from 'vitest';

/** The host's empty page (`WebPreviewFrame`), whose script Swift tests cannot run. */
const page = /Data\("""([\s\S]*?)"""/.exec(readFileSync('../Sources/GrafttyKit/Web/WebPreviews.swift', 'utf8'))![1];

it('cancels links that would replace the preview, and leaves the rest working', () => {
  const { window } = new JSDOM(page, { runScripts: 'dangerously' });
  window.dispatchEvent(new window.MessageEvent('message', { source: window, data: `
    <a id="web" href="https://example.com/">web</a> <a id="route" href="/sessions">route</a> <a id="empty" href="">empty</a>
    <svg><a xlink:href="https://example.com/"><text id="graph">node</text></a><a xlink:href="#end"><text id="graphHash">node</text></a></svg>
    <a id="hash" href="#end">hash</a> <a id="bare">bare</a> <button id="button">button</button>` }));
  const cancelled = ['web', 'route', 'empty', 'graph', 'graphHash', 'hash', 'bare', 'button'].filter((id) =>
    !window.document.getElementById(id)!.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true })));
  expect(cancelled).toEqual(['web', 'route', 'empty', 'graph']);
});
