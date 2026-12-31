import './styles.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { RouterProvider } from '@tanstack/react-router';
import { router } from './router';
import { applyTheme, hostTheme } from './theme/theme';
import { connectPresence } from './presence';
import { needsApproval } from './preferences';
import { BrowserApproval, endVisit } from './browserApproval';

const root = createRoot(document.getElementById('root')!);
function start(expires?: number, remaining?: number) {
  const disconnect = connectPresence();
  const end = expires ? new Date(expires * 1000) : undefined;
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
      {end && <div className="browser-deadline">Web access ends {end.toLocaleString()}</div>}
      <RouterProvider router={router} />
    </StrictMode>,
  ));
}

if (needsApproval) root.render(<BrowserApproval onReady={start} />);
else start();

declare module '@tanstack/react-router' {
  interface Register {
    router: typeof router;
  }
}
