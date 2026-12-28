import { useState } from 'react';
import { Dialog } from '../components/Dialog';
import { HostError, paneCommand } from '../host';

/** Keep the confirmation tied to the original session even if focus changes. */
export function usePaneClose(setProblem: (message: string | null) => void, onClosed?: () => void) {
  const [closing, setClosing] = useState<{ session: string; message: string } | null>(null);
  const [busy, setBusy] = useState(false);
  const close = async (session: string, confirmed = false) => {
    if (busy || (closing && !confirmed)) return;
    setBusy(true);
    setProblem(null);
    try {
      await paneCommand({ type: 'close', target: session, ...(confirmed ? {} : { confirmIfRunning: true }) });
      setClosing(null);
      onClosed?.();
    } catch (error) {
      if (error instanceof HostError && error.code === 'running-process' && !confirmed) {
        setClosing({ session, message: error.message });
      } else {
        setClosing(null);
        setProblem(error instanceof Error ? error.message : String(error));
      }
    } finally {
      setBusy(false);
    }
  };
  const dialog = closing ? (
    <Dialog title="Close this pane?" action="Close pane" danger busy={busy} onClose={() => setClosing(null)} onSubmit={() => void close(closing.session, true)}>
      <p>{closing.message}</p>
    </Dialog>
  ) : null;
  return { closePane: (session: string) => void close(session), dialog };
}
