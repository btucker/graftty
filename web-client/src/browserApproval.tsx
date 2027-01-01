import { useEffect, useState } from 'react';

const key = 'graftty.browserSession';
const isolated = { mode: 'same-origin', credentials: 'omit', redirect: 'error', cache: 'no-store' } as const;
let session: string | undefined;

export function endVisit() {
  session = undefined;
  try { sessionStorage.removeItem(key); } catch { /* Storage unavailable. */ }
  document.body.replaceChildren('Web access ended.');
  location.replace('/');
}

// A cookie would also go to other HTTPS services on this MagicDNS name.
// Keep the bearer in this tab and send it only to our own origin.
export async function hostFetch(path: string, init?: RequestInit): Promise<Response> {
  if (!session) return fetch(path, init);
  if (new URL(path, location.href).origin !== location.origin) throw new Error('Expected a host path');
  const headers = new Headers(init?.headers);
  headers.set('Authorization', 'Bearer ' + session);
  const response = await fetch(path, { ...init, ...isolated, headers });
  if (response.status === 401) endVisit();
  return response;
}

export function BrowserApproval({ onReady }: { onReady: (expires: number, remaining: number) => void }) {
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(true);
  useEffect(() => {
    async function resume() {
      let saved: string | null = null;
      try { saved = sessionStorage.getItem(key); } catch { /* The visit lasts until reload. */ }
      if (saved) {
        const response = await fetch('/browser/session', { ...isolated, headers: { Authorization: 'Bearer ' + saved } });
        if (response.ok) {
          const { expires, remaining } = await response.json();
          session = saved;
          onReady(expires, remaining);
          return;
        }
        sessionStorage.removeItem(key);
        setMessage('Access ended. Use a new code from the Mac.');
      }
      setBusy(false);
    }
    void resume().catch(() => setMessage('Check your connection and allow tab storage, then reload.'));
  }, [onReady]);

  async function redeem(input: HTMLInputElement) {
    setBusy(true);
    const code = input.value.trim();
    input.value = '';
    try {
      const reply = await fetch('/browser/redeem', {
        ...isolated, method: 'POST', body: JSON.stringify(code),
        headers: { 'X-Graftty-Request': '1', 'Content-Type': 'application/json' },
      });
      if (reply.ok) {
        const { token, expires, remaining } = await reply.json();
        try { sessionStorage.setItem(key, token); } catch { /* The visit lasts until reload. */ }
        session = token;
        onReady(expires, remaining);
        return;
      }
      setMessage('Check the code in Web Access on the Mac. After several attempts, wait 30 seconds.');
    } catch {
      setMessage('Could not connect. Check Web Access on the Mac, then try again.');
    }
    setBusy(false);
  }

  return <main className="browser-approval">
    <form autoComplete="off" onSubmit={event => {
      event.preventDefault();
      void redeem(event.currentTarget.elements.namedItem('code') as HTMLInputElement);
    }}>
      <h1>Open Graftty Web</h1>
      <p>Enter the code from Web Access in Graftty Settings on your Mac.
        This grants terminal access. Use only a trusted browser.</p>
      <label>One-time code<input name="code" type="password" autoComplete="off" required disabled={busy} /></label>
      {message && <p role="alert">{message}</p>}
      <button disabled={busy}>Connect</button>
    </form>
  </main>;
}
