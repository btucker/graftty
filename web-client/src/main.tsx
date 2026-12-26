import './styles.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { RouterProvider } from '@tanstack/react-router';
import { router } from './router';
import { applyTheme, hostTheme } from './theme/theme';

// Waiting a moment avoids painting dark first on a light host.
const theme = hostTheme().then((colors) => { if (colors) applyTheme(colors); });
const moment = new Promise((resolve) => { setTimeout(resolve, 1000); });
void Promise.race([theme, moment]).then(() => createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <RouterProvider router={router} />
  </StrictMode>,
));

declare module '@tanstack/react-router' {
  interface Register {
    router: typeof router;
  }
}
