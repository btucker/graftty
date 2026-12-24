import { useState, type ReactNode } from 'react';
import './chat.css';
import { Composer } from './Composer';
import { useDraft } from './drafts';
import { RequestCard } from './Requests';
import { Conversation } from './Conversation';
import { useAgentChat } from './useAgentChat';
import type { ChatRequest } from './transcript';

/** Shown while the agent waits for something the host could not describe. */
const UNLISTED: ChatRequest = { id: 'unlisted', kind: 'other', summary: '', canAnswerInChat: false };

export function ChatPanel({ worktreePath, agentID, conversationID, name, canPreview = false, sendsMidTurn = false, question, onTerminal }: {
  worktreePath: string; agentID: string; conversationID: string | undefined; name: string;
  /** Whether this host can open the worktree's shared files. */
  canPreview?: boolean;
  /** The agent takes messages while it works, without a queue. */
  sendsMidTurn?: boolean;
  /** What the agent asked when it stopped. */
  question?: ReactNode;
  /** Shows the agent's terminal in place of Chat. Left out for an agent without one. */
  onTerminal?: () => void;
}) {
  const chat = useAgentChat(worktreePath, agentID, conversationID);
  const composer = useDraft(`${worktreePath}\n${agentID}`);
  /** Raised to bring the end of the conversation back into view. */
  const [jump, setJump] = useState(0);
  const { state } = chat;
  const report = async (outcome: Promise<string | null>) => {
    const [, change] = composer;
    change(() => ({ problem: null }));
    const problem = await outcome;
    change(() => ({ problem }));
    return problem === null;
  };
  const terminal = onTerminal ? <button type="button" className="button" onClick={onTerminal}>Show terminal</button> : null;
  if (state.kind === 'connecting') return <div className="chat-empty">Opening conversation…</div>;
  if (state.kind === 'unavailable') {
    return (
      <div className="chat-empty">
        <p>{state.reason}</p>
        <button type="button" className="button" onClick={chat.retry}>Try again</button> {terminal}
      </div>
    );
  }
  const { chat: snapshot, live } = state;
  const { requests, turnState, endedReason, terminalDraft } = snapshot;
  const unlisted = onTerminal && !endedReason && turnState === 'waitingOnRequest' && requests.length === 0;
  // Claude reports its input box. A reply types into it, so the box has to be known to be empty.
  const draftIsClear = agentID.startsWith('claude') ? terminalDraft === '' : !terminalDraft;
  const stopped = question && !endedReason && turnState === 'idle' && requests.length === 0 && draftIsClear;
  return (
    <section className="chat" aria-label={`Chat with ${name}`}>
      <Conversation chat={snapshot} name={name} worktreePath={worktreePath} canPreview={canPreview} jump={jump} />
      <div className="chat-footer">
        {live ? null : <div className="chat-note" role="status">{state.reason ? `${state.reason} ` : ''}Reconnecting…</div>}
        {stopped ? <div className="chat-request"><small className="chat-waiting">Waiting for you</small>{question}</div> : null}
        {(unlisted ? [UNLISTED] : requests).map((request) => (
          <RequestCard key={request.id} request={request} live={live} onTerminal={onTerminal} onAnswer={(decision) => chat.answer(request.id, decision)} />
        ))}
        {endedReason
          ? <div className="chat-note">{endedReason}</div>
          : <Composer chat={snapshot} name={name} live={live} composer={composer} sendsMidTurn={sendsMidTurn} actions={chat} report={report}
                      onSend={() => setJump((count) => count + 1)} />}
      </div>
    </section>
  );
}
