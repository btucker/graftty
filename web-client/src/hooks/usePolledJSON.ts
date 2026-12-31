import { hostFetch } from '../browserApproval';
import { useEffect, useRef, useState } from 'react';

export type Polled<T> = { kind: 'loading' } | { kind: 'error'; message: string } | { kind: 'ready'; value: T };

/** Polls a host list, keeping the last good answer and rendering only when it changes. `parse` and `headers` must be stable. */
export function usePolledJSON<T>(path: string, parse: (json: unknown) => T, pollMs: number, headers?: Record<string, string>): Polled<T> {
  const [state, setState] = useState<Polled<T>>({ kind: 'loading' });
  const haveDataRef = useRef(false);
  const lastRawRef = useRef<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    const poll = async () => {
      try {
        const res = await hostFetch(path, { credentials: 'same-origin', headers });
        if (!res.ok) throw new Error(`${path} → ${res.status}`);
        const json: unknown = await res.json();
        if (cancelled) return;
        const raw = JSON.stringify(json);
        haveDataRef.current = true;
        if (raw === lastRawRef.current) return;      // unchanged — skip re-render
        lastRawRef.current = raw;
        setState({ kind: 'ready', value: parse(json) });
      } catch (err) {
        if (cancelled || haveDataRef.current) return; // keep last-good data
        setState({ kind: 'error', message: err instanceof Error ? err.message : String(err) });
      }
    };
    void poll();
    const timer = setInterval(poll, pollMs);
    return () => { cancelled = true; clearInterval(timer); };
  }, [path, parse, pollMs, headers]);

  return state;
}
