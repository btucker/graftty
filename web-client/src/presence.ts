import { webSocketProtocols, webSocketURL } from './host';

// Keep the breadcrumb accurate even when this tab has no terminal or chat.
// A fresh upgrade always repeats both the credential and origin checks.
export function connectPresence() {
  let retry: number | undefined;
  let delay = 1000;
  let socket: WebSocket | undefined;
  let pending: AbortController | undefined;
  function disconnect() {
    pending?.abort();
    window.clearTimeout(retry);
    if (socket) {
      socket.onclose = null;
      socket.close();
      socket = undefined;
    }
  }
  function reconnect() {
    retry = window.setTimeout(connect, delay);
    delay = Math.min(delay * 2, 30000);
  }
  async function connect() {
    disconnect();
    const request = new AbortController();
    pending = request;
    try {
      const protocols = await webSocketProtocols(request.signal);
      if (request.signal.aborted) return;
      socket = new WebSocket(webSocketURL('/ws/presence'), protocols);
      socket.onopen = () => { delay = 1000; };
      socket.onclose = reconnect;
    } catch {
      if (!request.signal.aborted) reconnect();
    }
  }
  const events = new AbortController();
  const options = { signal: events.signal };
  window.addEventListener('pagehide', disconnect, options);
  window.addEventListener('pageshow', event => { if (event.persisted) void connect(); }, options);
  window.addEventListener('online', connect, options);
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && socket?.readyState !== WebSocket.OPEN) void connect();
  }, options);
  void connect();
  return () => { events.abort(); disconnect(); };
}
