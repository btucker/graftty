import { afterEach, expect, it, vi } from 'vitest';
import { connectPresence } from './presence';

afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

it('opens one authenticated presence socket and retries after a disconnect', async () => {
  vi.useFakeTimers();
  const sockets: Socket[] = [];
  class Socket {
    onclose?: () => void;
    close = vi.fn();
    constructor(readonly url: string, readonly protocols: string[]) { sockets.push(this); }
  }
  vi.stubGlobal('WebSocket', Socket);
  vi.stubGlobal('fetch', vi.fn(async () => new Response('ticket')));
  const stop = connectPresence();
  await vi.advanceTimersByTimeAsync(0);
  expect(sockets[0].url).toMatch(/\/ws\/presence$/);
  expect(sockets[0].protocols).toEqual(['graftty', 'graftty-auth.ticket']);
  sockets[0].onclose?.();
  await vi.advanceTimersByTimeAsync(1000);
  expect(sockets).toHaveLength(2);
  window.dispatchEvent(new Event('pagehide'));
  expect(sockets[1].close).toHaveBeenCalledOnce();
  window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
  await vi.advanceTimersByTimeAsync(0);
  expect(sockets).toHaveLength(3);
  stop();
  expect(sockets[2].close).toHaveBeenCalledOnce();
});
