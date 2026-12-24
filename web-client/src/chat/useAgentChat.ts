import { useCallback, useEffect, useRef, useState } from 'react';
import { newID, webSocketProtocols, webSocketURL } from '../host';
import {
  applyUpdate, submissionProblem,
  type ChatSnapshot, type ClientMessage, type Decision, type ServerMessage, type Submission,
} from './transcript';

export type ChatState =
  | { kind: 'connecting' }
  /** `live` is false while the last conversation stays on screen during a reconnect. */
  | { kind: 'open'; chat: ChatSnapshot; live: boolean }
  | { kind: 'unavailable'; reason: string };

export interface AgentChat {
  state: ChatState;
  /** Resolves to why the message was not sent, or null when the agent has it. */
  submit: (text: string, options?: { mode?: Submission['mode']; images?: string[] }) => Promise<string | null>;
  answer: (requestID: string, decision: Decision) => void;
  cancelQueued: (submissionID: string) => void;
  promoteQueued: (submissionID: string) => void;
  interrupt: () => void;
}

// Not `terminalDraft`: this viewer has nowhere to show the terminal's unsent text.
const FEATURES = ['midTurnSteering', 'images'];
const MAX_RETRY_MS = 15_000;

export function useAgentChat(worktreePath: string, agentID: string): AgentChat {
  const [state, setState] = useState<ChatState>({ kind: 'connecting' });
  const socketRef = useRef<WebSocket | null>(null);
  const chatRef = useRef<ChatSnapshot | null>(null);
  const pendingRef = useRef(new Map<string, (problem: string | null) => void>());

  useEffect(() => {
    const abort = new AbortController();
    const pending = pendingRef.current;
    let retry: ReturnType<typeof setTimeout> | undefined;
    let attempt = 0;
    let finished = false;
    chatRef.current = null;
    setState({ kind: 'connecting' });

    const show = (chat: ChatSnapshot, live = true) => {
      chatRef.current = chat;
      setState({ kind: 'open', chat, live });
    };
    const receive = (message: ServerMessage) => {
      if ('snapshot' in message) {
        attempt = 0;
        show(message.snapshot._0);
      } else if ('update' in message) {
        if (chatRef.current) show(applyUpdate(chatRef.current, message.update._0));
      } else if ('submitted' in message) {
        const { submissionID, result } = message.submitted;
        pending.get(submissionID)?.(submissionProblem(result));
        pending.delete(submissionID);
      } else if ('unavailable' in message) {
        finished = true;
        setState({ kind: 'unavailable', reason: message.unavailable.reason });
      }
    };
    const disconnected = () => {
      socketRef.current = null;
      for (const settle of pending.values()) settle(submissionProblem({ uncertain: {} }));
      pending.clear();
      if (abort.signal.aborted || finished) return;
      if (chatRef.current) show(chatRef.current, false);
      retry = setTimeout(connect, Math.min(MAX_RETRY_MS, 500 * 2 ** attempt));
      attempt += 1;
    };
    async function connect() {
      try {
        const protocols = await webSocketProtocols(abort.signal);
        if (abort.signal.aborted) return;
        const socket = new WebSocket(webSocketURL('/ws/chat'), protocols);
        socketRef.current = socket;
        socket.onopen = () => send(socket, { open: { worktreePath, agentID, features: FEATURES } });
        socket.onmessage = (event) => { if (socketRef.current === socket) receive(JSON.parse(String(event.data)) as ServerMessage); };
        socket.onclose = () => { if (socketRef.current === socket) disconnected(); };
      } catch {
        if (!abort.signal.aborted) disconnected();
      }
    }
    void connect();
    return () => {
      abort.abort();
      clearTimeout(retry);
      const socket = socketRef.current;
      disconnected();
      socket?.close();
    };
  }, [worktreePath, agentID]);

  const post = useCallback((message: ClientMessage): boolean => {
    const socket = socketRef.current;
    if (socket?.readyState !== WebSocket.OPEN) return false;
    send(socket, message);
    return true;
  }, []);

  const submit = useCallback<AgentChat['submit']>((text, options = {}) => new Promise((resolve) => {
    const binding = chatRef.current?.binding;
    const submissionID = newID();
    if (binding) pendingRef.current.set(submissionID, resolve);
    if (binding && post({ submit: { _0: { binding, submissionID, text, ...options } } })) return;
    pendingRef.current.delete(submissionID);
    resolve('Not connected. Your message was not sent.');
  }), [post]);

  const withBinding = (message: (binding: ChatSnapshot['binding']) => ClientMessage) => {
    if (chatRef.current) post(message(chatRef.current.binding));
  };
  return {
    state,
    submit,
    answer: (requestID, decision) => withBinding((binding) => ({ answer: { binding, requestID, decision } })),
    cancelQueued: (submissionID) => withBinding((binding) => ({ cancelQueued: { binding, submissionID } })),
    promoteQueued: (submissionID) => withBinding((binding) => ({ promoteQueued: { binding, submissionID } })),
    interrupt: () => withBinding((binding) => ({ interrupt: { binding } })),
  };
}

function send(socket: WebSocket, message: ClientMessage) { socket.send(JSON.stringify(message)); }
