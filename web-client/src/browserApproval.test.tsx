import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { BrowserApproval, hostFetch } from './browserApproval';
import { connectBrowser } from './browserPairing';

vi.mock('./browserPairing', async importOriginal => ({
  ...await importOriginal<typeof import('./browserPairing')>(), connectBrowser: vi.fn(),
}));

afterEach(() => { cleanup(); vi.unstubAllGlobals(); vi.clearAllMocks(); });

it('shows a matching number and waits for approval before sending authenticated requests', async () => {
  const fetch = vi.fn().mockResolvedValue(new Response('ok'));
  vi.stubGlobal('fetch', fetch);
  let approve!: () => void;
  vi.mocked(connectBrowser).mockImplementationOnce(async (invite, show) => {
    expect(invite).toBe('example');
    show('123456');
    await new Promise<void>(resolve => { approve = resolve; });
    return { token: 'tab-secret', remaining: 42 };
  });
  const ready = vi.fn();
  render(<BrowserApproval invite="example" onReady={ready} />);
  await screen.findByText('12 34 56');
  expect(ready).not.toHaveBeenCalled();
  approve();
  await waitFor(() => expect(ready).toHaveBeenCalledWith(42));
  await hostFetch('/sessions');
  expect(fetch.mock.calls[0][1].credentials).toBe('omit');
  expect(new Headers(fetch.mock.calls[0][1].headers).get('Authorization')).toBe('Bearer tab-secret');
  await expect(hostFetch('//other.test/')).rejects.toThrow();
  expect(fetch).toHaveBeenCalledOnce();
});

it('offers no way to request approval from an ordinary link', async () => {
  vi.mocked(connectBrowser).mockResolvedValueOnce(undefined);
  render(<BrowserApproval onReady={vi.fn()} />);
  await screen.findByText(/Pair Browser/);
  expect(screen.queryByRole('button')).toBeNull();
});

it('accepts an invitation pasted into the already open tab and clears its fragment', async () => {
  vi.mocked(connectBrowser).mockResolvedValueOnce(undefined).mockResolvedValueOnce({ token: 'next', remaining: 60 });
  const ready = vi.fn();
  render(<BrowserApproval onReady={ready} />);
  await screen.findByText(/Pair Browser/);
  window.location.hash = 'pair=second';
  await waitFor(() => expect(ready).toHaveBeenCalledWith(60));
  expect(location.hash).toBe('');
  expect(vi.mocked(connectBrowser).mock.calls[1][0]).toBe('second');
});

it('explains how to retry when an invitation fails', async () => {
  vi.mocked(connectBrowser).mockResolvedValueOnce(undefined);
  render(<BrowserApproval invite="expired" onReady={vi.fn()} />);
  await screen.findByText(/new invitation/i);
});

it('keeps layout preferences after reloading a paired site', async () => {
  const marker = document.createElement('meta');
  marker.name = 'browser-approval';
  document.head.appendChild(marker);
  try {
    vi.resetModules();
    const { preferences } = await import('./preferences');
    preferences().setItem('rail-width', '320');
    vi.resetModules();
    expect((await import('./preferences')).preferences().getItem('rail-width')).toBe('320');
  } finally {
    marker.remove();
    localStorage.removeItem('rail-width');
  }
});
