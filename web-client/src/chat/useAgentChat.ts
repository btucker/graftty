import { useCallback, useEffect, useRef, useState } from 'react';
import { newID, webSocketProtocols, webSocketURL } from '../host';
import {
  applyUpdate, submissionProblem,
  type ChatSnapshot, type ClientMessage, type Decision, type ServerMessage, type Submission,
} from './transcript';

export type ChatState =
  | { kind: 'connecting' }
  /** `live` is false while the last conversation stays on screen during a reconnect. `reason` is the host's last refusal. */
  | { kind: 'open'; chat: ChatSnapshot; live: boolean; reason?: string }
  | { kind: 'unavailable'; reason: string };

/** Resolves to why the agent did not take a command, or null when it did. */
type Outcome = Promise<string | null>;
export interface AgentChat {
  state: ChatState;
  submit: (text: string, options?: { mode?: Submission['mode']; images?: string[] }) => Outcome;
  answer: (requestID: string, decision: Decision) => Outcome;
  cancelQueued: (submissionID: string) => Outcome;
  promoteQueued: (submissionID: string) => Outcome;
  interrupt: () => Outcome;
  /** Opens the conversation again after `unavailable`. */
  retry: () => void;
}

/** A command the host has not replied to yet. */
interface Pending { settle: (problem: string | null) => void; refused: string; lost: string }

// Not `terminalDraft`: this viewer has nowhere to show the terminal's unsent text.
const FEATURES = ['midTurnSteering', 'images'];
const MAX_RETRY_MS = 15_000;
const LOST = 'The connection dropped before the Mac replied. Try again.';

/** `conversationID` is the agent's current conversation: a socket serves only the one it opened. */
export function useAgentChat(worktreePath: string, agentID: string, conversationID: string | undefined): AgentChat {
  const [state, setState] = useState<ChatState>({ kind: 'connecting' });
  const [round, setRound] = useState(0);
  const socketRef = useRef<WebSocket | null>(null);
  const chatRef = useRef<ChatSnapshot | null>(null);
  const pendingRef = useRef(new Map<string, Pending>());

  useEffect(() => {
    const abort = new AbortController();
    const pending = pendingRef.current;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let attempt = 0;
    let opening = 0;
    let finished = false;
    let reason: string | undefined;
    chatRef.current = null;
    setState({ kind: 'connecting' });

    const show = (chat: ChatSnapshot, live = true) => {
      chatRef.current = chat;
      setState({ kind: 'open', chat, live, reason });
    };
    const settle = (key: string, problem: (command: Pending) => string | null) => {
      const command = pending.get(key);
      pending.delete(key);
      command?.settle(problem(command));
    };
    const receive = (message: ServerMessage) => {
      if ('snapshot' in message) {
        attempt = 0;
        reason = undefined;
        show(message.snapshot._0);
      } else if ('update' in message) {
        if (chatRef.current) show(applyUpdate(chatRef.current, message.update._0));
      } else if ('submitted' in message) {
        settle(`submit:${message.submitted.submissionID}`, () => submissionProblem(message.submitted.result));
      } else if ('answered' in message) {
        settle(`answer:${message.answered.requestID}`, ({ refused }) => (message.answered.accepted ? null : refused));
      } else if ('queueUpdated' in message) {
        settle(`queue:${message.queueUpdated.submissionID}`, ({ refused }) => (message.queueUpdated.accepted ? null : refused));
      } else if ('interrupted' in message) {
        // The turn can end by itself while the request is on its way.
        const stopped = message.interrupted.accepted || chatRef.current?.turnState === 'idle';
        settle('interrupt', ({ refused }) => (stopped ? null : refused));
      } else if ('unavailable' in message) {
        reason = message.unavailable.reason;
        // A Mac or agent that is still coming back refuses for a moment, so keep the conversation and ask again.
        if (chatRef.current) { socketRef.current?.close(); return; }
        finished = true;
        setState({ kind: 'unavailable', reason });
      }
    };
    const drop = () => {
      const socket = socketRef.current;
      socketRef.current = null;
      for (const key of [...pending.keys()]) settle(key, ({ lost }) => lost);
      return socket;
    };
    const disconnected = () => {
      drop();
      if (abort.signal.aborted || finished) return;
      if (chatRef.current) show(chatRef.current, false);
      timer = setTimeout(connect, Math.min(MAX_RETRY_MS, 500 * 2 ** attempt));
      attempt += 1;
    };
    async function connect() {
      const turn = ++opening;
      const superseded = () => abort.signal.aborted || turn !== opening;
      try {
        const protocols = await webSocketProtocols(abort.signal);
        if (superseded()) return;
        const socket = new WebSocket(webSocketURL('/ws/chat'), protocols);
        socketRef.current = socket;
        socket.onopen = () => send(socket, { open: { worktreePath, agentID, features: FEATURES } });
        socket.onmessage = (event) => { if (socketRef.current === socket) receive(JSON.parse(String(event.data)) as ServerMessage); };
        socket.onclose = () => { if (socketRef.current === socket) disconnected(); };
      } catch {
        if (!superseded()) disconnected();
      }
    }
    void connect();
    // Phones freeze timers and can drop the socket without a close event while the page is hidden.
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState !== 'visible' || finished || socketRef.current?.readyState === WebSocket.OPEN) return;
      clearTimeout(timer);
      drop()?.close();
      if (chatRef.current) show(chatRef.current, false);
      attempt = 0;
      void connect();
    }, { signal: abort.signal });
    return () => {
      abort.abort();
      clearTimeout(timer);
      drop()?.close();
    };
  }, [worktreePath, agentID, conversationID, round]);

  const ask = useCallback((
    key: string, refused: string, message: (binding: ChatSnapshot['binding']) => ClientMessage, lost = LOST,
  ): Outcome => new Promise((settle) => {
    const socket = socketRef.current;
    const binding = chatRef.current?.binding;
    if (!binding || socket?.readyState !== WebSocket.OPEN) { settle('Not connected. Try again in a moment.'); return; }
    pendingRef.current.set(key, { settle, refused, lost });
    send(socket, message(binding));
  }), []);

  return {
    state,
    submit: (text, options = {}) => {
      const submissionID = newID();
      return ask(`submit:${submissionID}`, '', (binding) => ({ submit: { _0: { binding, submissionID, text, ...options } } }),
        submissionProblem({ uncertain: {} })!);
    },
    answer: (requestID, decision) => ask(`answer:${requestID}`, 'That request was already answered, or the agent did not take it.',
      (binding) => ({ answer: { binding, requestID, decision } })),
    cancelQueued: (submissionID) => ask(`queue:${submissionID}`, 'This message could not be removed from the queue.',
      (binding) => ({ cancelQueued: { binding, submissionID } })),
    promoteQueued: (submissionID) => ask(`queue:${submissionID}`, 'This message could not be sent now.',
      (binding) => ({ promoteQueued: { binding, submissionID } })),
    interrupt: () => ask('interrupt', 'The agent could not stop this turn.', (binding) => ({ interrupt: { binding } })),
    retry: () => setRound((round) => round + 1),
  };
}

function send(socket: WebSocket, message: ClientMessage) { socket.send(JSON.stringify(message)); }
