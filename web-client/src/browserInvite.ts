import { takeInvite } from './browserPairing';

// Remove secrets before the router captures the initial history entry.
export const browserInvite = takeInvite(new URL(location.href), path => history.replaceState(history.state, '', path));
