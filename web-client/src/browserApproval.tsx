import { useEffect, useState } from 'react';
import { connectBrowser, isolated, takeInvite } from './browserPairing';

let session: string | undefined;

export function endVisit() {
  session = undefined;
  document.body.replaceChildren('Web access ended.');
  location.reload();
}

export async function hostFetch(path: string, init?: RequestInit): Promise<Response> {
  if (!session) return fetch(path, init);
  if (new URL(path, location.href).origin !== location.origin) throw new Error('Expected a host path');
  const headers = new Headers(init?.headers);
  headers.set('Authorization', 'Bearer ' + session);
  const response = await fetch(path, { ...init, ...isolated, headers });
  if (response.status === 401) endVisit();
  return response;
}

export function BrowserApproval({ invite, onReady }: { invite?: string; onReady: (remaining: number) => void }) {
  const [activeInvite, setInvite] = useState(invite);
  useEffect(() => {
    const onHashChange = () => {
      const next = takeInvite(new URL(location.href), path => history.replaceState(history.state, '', path));
      if (next) setInvite(next);
    };
    window.addEventListener('hashchange', onHashChange);
    return () => window.removeEventListener('hashchange', onHashChange);
  }, []);
  const [code, setCode] = useState('');
  const [message, setMessage] = useState('Checking browser approval…');
  useEffect(() => {
    const request = new AbortController();
    void connectBrowser(activeInvite, setCode, request.signal).then(visit => {
      if (request.signal.aborted) return;
      if (!visit) {
        setCode('');
        setMessage(activeInvite
          ? 'Pairing didn’t complete. Keep Web Access visible on your Mac and choose Pair Browser for a new invitation.'
          : 'On your Mac, open Settings → Advanced → Web Access and choose Pair Browser. Scan the QR code or open the invitation link here.');
        return;
      }
      session = visit.token;
      onReady(visit.remaining);
    }).catch(() => {
      if (request.signal.aborted) return;
      setCode('');
      setMessage('Could not connect. Check the HTTPS connection and use a current browser with site storage enabled.');
    });
    return () => request.abort();
  }, [activeInvite, onReady]);
  return <main className="browser-approval">
    <section aria-live="polite">
      <h1>{code ? 'Pair this browser' : 'Graftty Web'}</h1>
      {code ? <>
        <strong>{code.match(/../g)?.join(' ')}</strong>
        <p>Accept on your Mac only if the numbers match. This browser will have terminal access until you revoke it.</p>
      </> : <p>{message}</p>}
    </section>
  </main>;
}
