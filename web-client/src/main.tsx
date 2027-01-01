import './styles.css';
import { browserInvite } from './browserInvite';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { RouterProvider } from '@tanstack/react-router';
import { router } from './router';
import { applyTheme, hostTheme } from './theme/theme';
import { connectPresence } from './presence';
import { BrowserApproval, endVisit } from './browserApproval';

const root = createRoot(document.getElementById('root')!);
function start(remaining?: number) {
  const disconnect = connectPresence();
  if (remaining !== undefined) {
    const deadline = Date.now() + remaining * 1000;
    const finish = () => { disconnect(); root.unmount(); endVisit(); };
    const check = () => { if (Date.now() >= deadline) finish(); };
    window.addEventListener('pageshow', check);
    document.addEventListener('visibilitychange', check);
    window.setTimeout(finish, remaining * 1000);
  }
  // Waiting a moment avoids painting dark first on a light host.
  const theme = hostTheme().then((colors) => { if (colors) applyTheme(colors); });
  const moment = new Promise((resolve) => { setTimeout(resolve, 1000); });
  void Promise.race([theme, moment]).then(() => root.render(
    <StrictMode>
      <RouterProvider router={router} />
    </StrictMode>,
  ));
}

if (document.querySelector('meta[name="browser-approval"]')) root.render(<BrowserApproval invite={browserInvite} onReady={start} />);
else start();

declare module '@tanstack/react-router' {
  interface Register {
    router: typeof router;
  }
}
