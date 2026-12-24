import { useState } from 'react';

/** Browsers offer the clipboard only to secure pages, so elsewhere there is no button. */
export function CopyButton({ text }: { text: () => string }) {
  const [copied, setCopied] = useState(false);
  if (!navigator.clipboard) return null;
  const copy = async () => {
    try { await navigator.clipboard.writeText(text()); } catch { return; }
    setCopied(true);
    setTimeout(() => setCopied(false), 1500);
  };
  return <button type="button" className="chat-copy" onClick={() => void copy()}>{copied ? 'Copied' : 'Copy'}</button>;
}
