import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { BrowserApproval, hostFetch } from './browserApproval';

afterEach(() => { cleanup(); sessionStorage.clear(); vi.unstubAllGlobals(); });

it('waits for approval, exchanges the code without credentials in URLs, and resumes only after validation', async () => {
  const fetch = vi.fn().mockResolvedValueOnce(new Response('denied', { status: 403 }))
    .mockResolvedValueOnce(Response.json({ token: 'tab-secret', expires: 12345, remaining: 42 }))
    .mockResolvedValueOnce(Response.json({ expires: 12345, remaining: 40 }));
  vi.stubGlobal('fetch', fetch);
  const ready = vi.fn();
  const view = render(<BrowserApproval onReady={ready} />);
  expect(ready).not.toHaveBeenCalled();
  const submit = () => {
    fireEvent.change(screen.getByLabelText('One-time code'), { target: { value: 'example-code' } });
    fireEvent.click(screen.getByRole('button'));
  };
  submit();
  await screen.findByRole('alert');
  expect(ready).not.toHaveBeenCalled();
  submit();
  await waitFor(() => expect(ready).toHaveBeenCalledOnce());
  expect(ready).toHaveBeenCalledWith(12345, 42);
  expect(fetch.mock.calls[0][0]).toBe('/browser/redeem');
  expect(fetch.mock.calls[0][1]).toMatchObject({
    method: 'POST', credentials: 'omit', redirect: 'error', body: JSON.stringify('example-code'),
    headers: { 'X-Graftty-Request': '1', 'Content-Type': 'application/json' },
  });
  view.unmount();
  const resumed = vi.fn();
  render(<BrowserApproval onReady={resumed} />);
  await waitFor(() => expect(resumed).toHaveBeenCalledOnce());
  expect(resumed).toHaveBeenCalledWith(12345, 40);
  expect(fetch.mock.calls[2][0]).toBe('/browser/session');
  expect(new Headers(fetch.mock.calls[2][1].headers).get('Authorization')).toBe('Bearer tab-secret');
  await expect(hostFetch('//other.test/')).rejects.toThrow();
  expect(fetch).toHaveBeenCalledTimes(3);
});
