import { useEffect } from 'react';

export interface Draft { text: string; images: { url: string; data: string; size: number }[] }

const EMPTY: Draft = { text: '', images: [] };
// By agent, for this visit. Chat unmounts when its tab, pane or view changes.
const drafts = new Map<string, Draft>();

/** What was typed for an agent before its Chat was last closed. */
export const keptDraft = (agentID: string): Draft => drafts.get(agentID) ?? EMPTY;

/** Keeps the message being written. One on its way is not kept, so that it does not come back as unsent. */
export function useKeepDraft(agentID: string, draft: Draft, sending: boolean) {
  useEffect(() => {
    if (sending || (draft.text === '' && draft.images.length === 0)) drafts.delete(agentID);
    else drafts.set(agentID, draft);
  });
}
